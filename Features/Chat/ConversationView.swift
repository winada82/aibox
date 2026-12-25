import Foundation
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

struct ConversationView: View {
    let conversationID: String

    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var settings: SettingsStore

    @State private var draft = ""
    @State private var pendingAttachments: [ChatAttachment] = []
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var isLoadingImages = false
    @State private var showModelPicker = false
    @State private var showCamera = false
    @State private var showTemplates = false
    @State private var showPersona = false
    @State private var showFileImporter = false
    @State private var showPhotoPicker = false
    @StateObject private var voice = VoiceInputManager()
    @ObservedObject private var speechPlayer = SpeechPlayer.shared
    @FocusState private var inputFocused: Bool

    private enum VoiceTurnState: Equatable { case idle, listening, thinking, speaking, ready }
    @State private var voiceMode = false
    @AppStorage("voiceAutoMode") private var autoModeEnabled = false
    @State private var lastTranscriptChange = Date()
    @State private var autoListenGeneration = 0
    @State private var bargeInSpokenText = ""
    @State private var bargeUserText = ""
    @State private var lastBargeNorm = ""
    @State private var lastBargeRaw = ""
    @State private var bargePendingDelta = ""
    @State private var bargePendingRaw = ""
    @State private var lastBargeDiag = Date.distantPast
    @State private var interruptedSpoken = ""
    @State private var didBargeInterrupt = false
    @State private var lastBargeTx = Date.distantPast
    @State private var bargeHadTx = false
    @State private var bargeStartedAt = Date()
    /// 声学回声相关度（麦克风包络 vs 扬声器输出包络），≥0.55 判定为回声
    @State private var echoCorrelation: Double = 0
    /// 波形级回声相关度（麦克风 PCM vs 输出 PCM）：回声是同一段波形，相关度高
    @State private var echoWaveCorrelation: Double = 0
    /// 打断瞬间的麦克风峰值电平：≥0.03 说明有真人在说话，发送前不再用文字重合度丢弃
    @State private var bargeInterruptPeak: Float = 0
    @State private var turnState: VoiceTurnState = .idle
    @State private var liveText = ""
    @State private var isHolding = false
    @State private var holdCancel = false
    @State private var holdStartY: CGFloat = 0
    @State private var holdStartDate = Date()

    private var conversation: Conversation? {
        chat.conversation(with: conversationID)
    }

    private var provider: ProviderProfile? {
        settings.settings.activeProvider
    }

    private var currentModel: String {
        chat.activeModel(for: conversationID)
    }

    var body: some View {
        VStack(spacing: 0) {
            content
            if isHolding {
                holdRecordingPanel
                Divider()
            } else if !pendingAttachments.isEmpty {
                attachmentPreviewBar
                Divider()
            }
            if voiceMode {
                voiceModeCard
            } else {
                inputBar
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    showModelPicker = true
                } label: {
                    VStack(spacing: 1) {
                        HStack(spacing: 4) {
                            Text(conversation?.title ?? "对话")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            if let conversation, !conversation.systemPrompt.isEmpty {
                                Image(systemName: "person.crop.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.purple)
                            }
                        }
                        if let provider {
                            HStack(spacing: 3) {
                                Text("\(provider.name) · \(currentModel)")
                                    .lineLimit(1)
                                if settings.apiKey(for: provider).isEmpty {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                }
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 7, weight: .semibold))
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(BouncyButtonStyle(scale: 0.94))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showTemplates = true
                    } label: {
                        Label("提示词模板", systemImage: "text.badge.plus")
                    }
                    Button {
                        showPersona = true
                    } label: {
                        Label("会话人设", systemImage: "person.crop.circle")
                    }
                    Divider()
                    Button {
                        chat.regenerate(conversationID: conversationID)
                    } label: {
                        Label("重新生成回复", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) {
                        chat.clearMessages(conversationID)
                    } label: {
                        Label("清空消息", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet(conversationID: conversationID)
        }
        .sheet(isPresented: $showCamera) {
            CameraPicker { data in
                Task { @MainActor in
                    guard pendingAttachments.count < 6 else {
                        chat.errorMessage = "一个对话最多 6 张图片。"
                        return
                    }
                    if let attachment = chat.createAttachment(from: data) {
                        pendingAttachments.append(attachment)
                    } else {
                        chat.errorMessage = "照片处理失败，请重试。"
                    }
                }
            }
        }
        .sheet(isPresented: $showTemplates) {
            TemplatePickerSheet { template in
                insertTemplate(template)
            }
        }
        .sheet(isPresented: $showPersona) {
            PersonaSheet(conversationID: conversationID)
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.pdf, .plainText, .utf8PlainText, .text, .json, .commaSeparatedText, .xml],
                      allowsMultipleSelection: false) { result in
            handleFileImport(result)
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $pickerItems, matching: .images)
        .onDisappear {
            speechPlayer.stop()
            if voice.isRecording { voice.stop() }
        }
        .onChange(of: pickerItems) { _, items in
            handlePickerChange(items)
        }
        .onChange(of: chat.streamingConversationID) { _, newValue in
            handleStreamStateChanged(newValue)
        }
        .onChange(of: speechPlayer.speakingMessageID) { _, newValue in
            if voiceMode, turnState == .speaking, newValue == nil, !isHolding {
                restartListening()
            }
        }
        .alert("提示", isPresented: Binding(
            get: { chat.errorMessage != nil },
            set: { if !$0 { chat.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { chat.errorMessage = nil }
        } message: {
            Text(chat.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        if let conversation {
            if conversation.messages.isEmpty {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 20) {
                            ForEach(conversation.messages) { message in
                                MessageBubble(message: message, conversationID: conversationID)
                                    .id(message.id)
                                    .transition(.asymmetric(
                                        insertion: .opacity.combined(with: .move(edge: .bottom)),
                                        removal: .opacity
                                    ))
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("bottom")
                        }
                        .animation(.spring(response: 0.4, dampingFraction: 0.85),
                                   value: conversation.messages.count)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                    }
                    .onChange(of: conversation.messages.count) { _, _ in
                        scrollToBottom(proxy)
                    }
                    .onChange(of: conversation.messages.last?.content) { _, _ in
                        scrollToBottom(proxy)
                    }
                    .onAppear {
                        scrollToBottom(proxy)
                    }
                }
            }
        } else {
            VStack {
                Spacer()
                Text("会话已删除")
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 28))
                .foregroundStyle(Color.accentColor)
            Text("有什么我可以帮忙的？")
                .font(.title2.weight(.semibold))
            if let provider {
                Text("\(provider.name) · \(currentModel)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("输入问题，或按住麦克风说话。支持拍照、文件与 Markdown。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    private var attachmentPreviewBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingAttachments) { attachment in
                    ThumbnailView(attachment: attachment)
                        .overlay(alignment: .topTrailing) {
                            Button {
                                removeAttachment(attachment)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .padding(4)
                        }
                }
            }
            .padding(12)
        }
    }

    private var voiceModeCard: some View {
        VStack(spacing: 14) {
            VoiceOrbView(mode: orbMode)
                .onTapGesture {
                    // 自动对话模式下朗读中点按光球：跳过朗读，立即继续听
                    if autoModeEnabled, speechPlayer.speakingMessageID != nil {
                        speechPlayer.stop()
                    }
                }

            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: statusText)

            if turnState == .listening {
                Text(liveText.isEmpty ? (autoModeEnabled ? "请说话…" : "请说话，说完自动发送") : liveText)
                    .font(.callout)
                    .foregroundStyle(liveText.isEmpty ? Color.secondary : Color.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 24)
            }

            Button {
                toggleAutoMode()
            } label: {
                Label(autoModeEnabled ? "退出自动对话" : "开启自动对话（免按键）",
                      systemImage: autoModeEnabled ? "waveform.circle.fill" : "waveform.circle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(autoModeEnabled ? Color.white : Color.accentColor)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(
                        Capsule().fill(autoModeEnabled ? Color.accentColor : Color.accentColor.opacity(0.12))
                    )
                    .shadow(color: Color.accentColor.opacity(autoModeEnabled ? 0.35 : 0), radius: 8, y: 3)
            }
            .buttonStyle(BouncyButtonStyle(scale: 0.88))

            HStack(spacing: 32) {
                if turnState == .listening && !autoModeEnabled {
                    Button {
                        finishVoiceTurn()
                    } label: {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color.accentColor))
                            .shadow(color: Color.accentColor.opacity(0.35), radius: 8, y: 3)
                    }
                    .buttonStyle(BouncyButtonStyle(scale: 0.82))
                    .disabled(liveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachments.isEmpty)
                }
                if turnState == .ready && !autoModeEnabled {
                    holdToTalkButton
                }
                if turnState == .speaking {
                    Button {
                        speechPlayer.stop()
                    } label: {
                        Label("跳过朗读", systemImage: "forward.fill")
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    .buttonStyle(BouncyButtonStyle(scale: 0.86))

                    if !autoModeEnabled {
                        holdToTalkButton
                    }
                }
                if turnState == .ready || turnState == .speaking
                    || (autoModeEnabled && turnState == .listening) {
                    PhotosPicker(selection: $pickerItems, maxSelectionCount: 6, matching: .images) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 20))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color.accentColor.opacity(0.12)))
                    }
                    .buttonStyle(BouncyButtonStyle(scale: 0.85))
                    .disabled(pendingAttachments.count >= 6 || isLoadingImages)

                    Button {
                        showCamera = true
                    } label: {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 19))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color.accentColor.opacity(0.12)))
                    }
                    .buttonStyle(BouncyButtonStyle(scale: 0.85))
                    .disabled(pendingAttachments.count >= 6)
                }
                Button {
                    exitVoiceMode()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(BouncyButtonStyle(scale: 0.8))
            }
        }
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity)
        .background(.thinMaterial)
        .onAppear {
            voice.onEngineRestarted = { SpeechPlayer.shared.resumeEnginePlayback() }
            // P1（v56 任务书）：真实路由切换时输入/输出两侧回声参考缓冲成对重置
            voice.onAudioRouteChanged = { SpeechPlayer.shared.resetOutputEchoBuffers() }
        }
    }

    private var statusText: String {
        switch turnState {
        case .listening:
            return autoModeEnabled ? "自动对话中… 直接说话，停顿后自动发送" : "在听… 说完会自动发送"
        case .thinking: return "思考中…"
        case .speaking:
            return autoModeEnabled ? "朗读中… 直接说话即可打断" : "朗读中… 按住“按住说话”可打断"
        case .ready:
            return autoModeEnabled ? "自动对话已暂停，点「开启自动对话」继续" : "按住“按住说话”开始对话，松开自动发送"
        case .idle: return ""
        }
    }

    private var orbMode: VoiceOrbMode {
        switch turnState {
        case .listening: return .listening
        case .thinking: return .thinking
        case .speaking: return .speaking
        case .ready, .idle: return .idle
        }
    }

    private var holdToTalkButton: some View {
        Text("按住说话")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Capsule().fill(Color.accentColor))
            .shadow(color: Color.accentColor.opacity(isHolding ? 0.5 : 0.2),
                    radius: isHolding ? 10 : 4, y: 2)
            .scaleEffect(isHolding ? 1.08 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: isHolding)
            .contentShape(Capsule())
            .gesture(holdToTalkGesture)
    }

    /// ChatGPT 风格胶囊输入栏：左侧「+」，中间输入框，右侧 麦克风/发送/停止
    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Menu {
                Button {
                    showPhotoPicker = true
                } label: {
                    Label("照片", systemImage: "photo.on.rectangle")
                }
                .disabled(pendingAttachments.count >= 6 || isLoadingImages)

                Button {
                    showCamera = true
                } label: {
                    Label("拍照", systemImage: "camera")
                }
                .disabled(pendingAttachments.count >= 6)

                Button {
                    showFileImporter = true
                } label: {
                    Label("文件", systemImage: "doc.text")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.primary.opacity(0.06)))
                    .contentShape(Rectangle())
            }
            .disabled(chat.isStreaming)

            TextField("发消息…", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($inputFocused)
                .padding(.bottom, 5)

            Group {
                if chat.streamingConversationID == conversationID {
                    Button {
                        chat.stopStreaming()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(.systemBackground))
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(Color.primary))
                    }
                    .buttonStyle(BouncyButtonStyle(scale: 0.8))
                } else {
                    // 麦克风始终保留：挂了图片/文字时在旁边加发送按钮，
                    // 这样带图片也能按住说话（图片 + 语音一起发）
                    HStack(spacing: 6) {
                        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty {
                            Button {
                                send()
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Color(.systemBackground))
                                    .frame(width: 32, height: 32)
                                    .background(Circle().fill(Color.primary))
                                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                            }
                            .buttonStyle(BouncyButtonStyle(scale: 0.8))
                        }
                        Image(systemName: isHolding ? "waveform" : "mic.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isHolding ? Color.white : Color.primary.opacity(0.75))
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(isHolding ? Color.accentColor : Color.primary.opacity(0.08)))
                            .scaleEffect(isHolding ? 1.12 : 1.0)
                            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: isHolding)
                            .contentShape(Circle())
                            .gesture(holdToTalkGesture)
                    }
                }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .background(Capsule().fill(ChatTheme.composerFill))
        .overlay(Capsule().strokeBorder(ChatTheme.composerBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(ChatTheme.pageBackground)
    }

    private func handlePickerChange(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        isLoadingImages = true
        Task {
            var loaded: [ChatAttachment] = []
            var failed = 0
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let attachment = await chat.createAttachment(from: data) {
                    loaded.append(attachment)
                } else {
                    failed += 1
                }
            }
            await MainActor.run {
                let capacity = max(0, 6 - pendingAttachments.count)
                let accepted = Array(loaded.prefix(capacity))
                let overflow = loaded.count - accepted.count
                pendingAttachments.append(contentsOf: accepted)
                pickerItems = []
                isLoadingImages = false
                if failed > 0 || overflow > 0 {
                    var msg = ""
                    if failed > 0 { msg += "\(failed) 张图片读取失败，请重试。" }
                    if overflow > 0 { msg += "一个对话最多 6 张图片，多余的 \(overflow) 张未添加。" }
                    chat.errorMessage = msg
                }
            }
        }
    }

    private func removeAttachment(_ attachment: ChatAttachment) {
        pendingAttachments.removeAll { $0.id == attachment.id }
        try? FileManager.default.removeItem(at: attachment.fileURL)
    }

    private func send() {
        let text = draft
        let attachments = pendingAttachments
        // 被拒（如另一会话生成中）时保留草稿与附件，不丢用户输入
        if chat.send(text: text, attachments: attachments, in: conversationID) {
            draft = ""
            pendingAttachments = []
        }
    }

    private func insertTemplate(_ template: PromptTemplate) {
        let content = template.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        draft = draft.isEmpty ? content : draft + "\n\n" + content
        inputFocused = true
    }

    // MARK: - 语音对话模式（回合制：听 → 发 → 答 → 朗读 → 再听）

    private func startVoiceMode() {
        voiceMode = true
        liveText = ""
        if autoModeEnabled {
            startAutoListening()
        } else {
            turnState = .ready
        }
    }

    private func finishVoiceTurn() {
        guard voiceMode, turnState == .listening else { return }
        let text = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
        voice.stop()
        let attachments = pendingAttachments
        guard !text.isEmpty || !attachments.isEmpty else {
            chat.errorMessage = "没有听到声音，点麦克风重新开始。"
            exitVoiceMode()
            return
        }
        if chat.send(text: text, attachments: attachments, in: conversationID) {
            draft = ""
            pendingAttachments = []
            if chat.isStreaming {
                turnState = .thinking
            } else {
                exitVoiceMode()
            }
        } else {
            // 被拒（errorMessage 已由 ChatStore 设置）：回到待命，附件保留
            turnState = .ready
        }
    }

    /// 按钮切换自动对话（免按键）模式
    private func toggleAutoMode() {
        autoModeEnabled.toggle()
        if autoModeEnabled {
            startAutoListening()
        } else {
            autoListenGeneration += 1
            if voice.isRecording { voice.stop() }
            if turnState == .listening {
                liveText = ""
                turnState = .ready
            }
        }
    }

    private func restartListening() {
        guard voiceMode else { return }
        if autoModeEnabled {
            startAutoListening()
        } else {
            turnState = .ready
            liveText = ""
        }
    }

    // MARK: - 自动对话模式（免按键：听 → 停顿自动发 → 答 → 朗读 → 自动再听）

    /// 开始一轮自动监听；延迟等待音频会话从朗读切回录音
    private func startAutoListening(delay: TimeInterval = 0.5) {
        guard voiceMode, autoModeEnabled else { return }
        autoListenGeneration += 1
        let generation = autoListenGeneration
        liveText = ""
        lastTranscriptChange = Date()
        turnState = .listening
        Task {
            let ok = await voice.requestPermission()
            guard ok else {
                await MainActor.run {
                    chat.errorMessage = voice.errorMessage ?? "无法使用语音识别。"
                    if voiceMode && autoModeEnabled { turnState = .ready }
                }
                return
            }
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            let proceed = await MainActor.run { () -> Bool in
                guard voiceMode, autoModeEnabled, turnState == .listening,
                      generation == autoListenGeneration else { return false }
                return true
            }
            guard proceed else { return }
            // P1-1（任务书）：start 已异步化，路由等待用 Task.sleep，不再阻塞主线程
            await voice.start(
                onTranscript: { text in
                    if text != liveText {
                        lastTranscriptChange = Date()
                    }
                    liveText = text
                },
                onSilence: {
                    // 显式切回主线程：stopAndWaitFinal/handleAutoUtterance 都改 UI 状态
                    Task { @MainActor in
                        let final = await voice.stopAndWaitFinal()
                        handleAutoUtterance(final.isEmpty ? liveText : final)
                    }
                },
                onTaskFinished: { text in
                    handleAutoUtterance(text)
                }
            )
            await MainActor.run {
                // 等待期间可能已退出/换代：校验 generation 再落状态
                guard generation == autoListenGeneration else { return }
                if voice.isRecording {
                    startAutoWatchdog(generation: generation)
                } else {
                    chat.errorMessage = voice.errorMessage ?? "麦克风启动失败，请重试。"
                    turnState = .ready
                }
            }
        }
    }

    /// 文字稳定看门狗：识别文字连续 2 秒没有变化 → 视为说完，自动发送。
    /// 不依赖音频能量，环境嘈杂、静音检测失灵时的兜底触发
    private func startAutoWatchdog(generation: Int) {
        Task { @MainActor in
            while true {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled { return }
                guard generation == autoListenGeneration else { return }
                guard voiceMode, autoModeEnabled else { return }
                // 朗读打断监听阶段 turnState 仍为 .speaking：不退出，等打断完成
                guard turnState == .listening else {
                    if Task.isCancelled { return }
                    continue
                }
                let text = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if Date().timeIntervalSince(lastTranscriptChange) >= 2.0 {
                    handleAutoUtterance(text)
                    return
                }
            }
        }
    }

    /// 一句话结束（静音检测/文字看门狗/识别任务结束）：有内容则发送，没有则继续听
    private func handleAutoUtterance(_ raw: String) {
        guard voiceMode, autoModeEnabled, turnState == .listening else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        autoListenGeneration += 1
        voice.stop()
        guard !text.isEmpty else {
            // 没听到内容，继续监听下一句
            startAutoListening(delay: 0.3)
            return
        }
        // 发送前最后一道回声闸：AI 原文复读即使电平高、相关性因句间空档掉到 0，
        // 也不能发给模型。v49 现场两次把"哈喽看起来今天…"、"的按你告诉我的日期"
        // 这类朗读回声发了出去，根因就是旧逻辑要求 peak < 0.03 才做文字过滤。
        // 门槛从 4 字降到 2 字：2-3 字回声（如朗读里的"好的"）也会漏网。
        // 短文本的判定依赖"完全落在朗读原文里"（覆盖率 1.0），真人短句
        // 只要不与原文重合就不会被误杀
        if didBargeInterrupt, !interruptedSpoken.isEmpty, text.count >= 2 {
            let echoScore = spokenEchoScore(text, spoken: interruptedSpoken)
            if echoScore >= 0.6 {
                DiagReport.send("barge-discard-final score=\(String(format: "%.2f", echoScore)) text=<\(text.prefix(30))>")
                didBargeInterrupt = false
                interruptedSpoken = ""
                liveText = ""
                startAutoListening(delay: 0.3)
                return
            }
        }
        didBargeInterrupt = false
        interruptedSpoken = ""
        DiagReport.send("auto-send text=<\(text.prefix(30))>")
        let attachments = pendingAttachments
        if chat.send(text: text, attachments: attachments, in: conversationID) {
            draft = ""
            pendingAttachments = []
            liveText = ""
            if chat.isStreaming {
                turnState = .thinking
            } else {
                startAutoListening()
            }
        } else {
            // 被拒（errorMessage 已由 ChatStore 设置）：附件保留，继续听下一句
            startAutoListening()
        }
    }

    // MARK: - 朗读打断（barge-in）：自动模式朗读期间麦克风常开，说话即打断

    /// 朗读开始时启动打断监听：拾音与朗读走同一音频引擎，并开启系统级回声消除
    /// （VPIO，ChatGPT 语音同款技术）——扬声器朗读声在到达识别器之前就从麦克风
    /// 信号中减掉，真人声音不再被回声淹没；文字过滤保留作第二道防线。
    /// 启动失败不再静默：上报服务器 + 自动重试（音频路由切换常需数百毫秒），仍失败则明确提示用户
    private func startBargeInListening(attempt: Int = 1) {
        autoListenGeneration += 1
        let generation = autoListenGeneration
        lastTranscriptChange = Date()
        lastBargeTx = Date()
        bargeHadTx = false
        bargeStartedAt = Date()
        echoCorrelation = 0
        echoWaveCorrelation = 0
        bargeInterruptPeak = 0
        // P1-1（任务书）：start 异步化后在 Task 中等待；完成后必须校验 generation，
        // 防止旧一轮的启动结果污染新一轮状态
        Task { @MainActor in
            await voice.start(
                onTranscript: { text in
                    lastBargeTx = Date()
                    bargeHadTx = true
                    handleBargeInTranscript(text, generation: generation)
                },
                onSilence: nil,
                onTaskFinished: { _ in
                    // 识别任务在朗读中途结束（超时/判定完结）：重启打断监听继续听；
                    // 已打断（turnState 已变）或朗读已结束则不再重启
                    DiagReport.send("barge-task-end attempt=\(attempt) state=\(turnState)")
                    guard turnState == .speaking, generation == autoListenGeneration else { return }
                    lastBargeNorm = ""
                    lastBargeRaw = ""
                    bargePendingDelta = ""
                    bargePendingRaw = ""
                    lastBargeTx = Date()
                    voice.restartRecognitionTask()
                },
                   echoCancellation: true)
            guard generation == autoListenGeneration else { return }
            if voice.isRecording {
                DiagReport.send("barge-mic-ok attempt=\(attempt) aec=\(voice.echoCancellationActive)")
                startAutoWatchdog(generation: generation)
                startBargeStallWatchdog(generation: generation)
                startEchoCorrelationWatchdog(generation: generation)
            } else {
                let err = voice.errorMessage ?? "unknown"
                DiagReport.send("barge-mic-fail attempt=\(attempt) err=\(err)")
                if attempt < 3 && turnState == .speaking {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    guard turnState == .speaking, generation == autoListenGeneration else { return }
                    startBargeInListening(attempt: attempt + 1)
                } else {
                    chat.errorMessage = "朗读期间麦克风启动失败：\(err)。可点按圆圈跳过朗读。"
                }
            }
        }
    }

    /// 声学回声看门狗 + VAD 打断（ChatGPT 式随时打断）：
    /// 每 0.3 秒比较一次麦克风包络与扬声器输出包络。
    /// 1) 相关度高 = 麦克风听到的跟着扬声器在播的内容走（回声）；
    /// 2) 连续两次出现「人声特征」（电平 ≥0.03 且包络相关 <0.25，回声实测 ≥0.33）
    ///    → VAD 触发，立即停止朗读并进入监听，不等识别器出字，
    ///    用户说的话由流式识别随后补齐。
    /// 统一打断入口（任务书 §6）：声学 VAD / 单字打断词 / 累积文字三个检测源
    /// 都收敛到这里。幂等：只有 turnState == .speaking 且 generation 匹配才生效，
    /// 重复触发不会执行多次 stop；停朗读时保留共享音频引擎与当前识别会话，
    /// 用户已说出的文字（userText）原样保留，不会丢失开头。
    @discardableResult
    private func performBargeIn(reason: String, spoken: String, userText: String,
                                peak: Float, generation: Int) -> Bool {
        guard generation == autoListenGeneration, turnState == .speaking else { return false }
        // P0-1（任务书）：先合并打断前已缓存的用户识别文字（pending），再清空。
        // 声学 VAD 触发时 ASR 可能已识别出前一两个字，传空串也不能把它们丢掉；
        // 前缀重合时取长者，避免重复拼接
        let mergedUserText: String
        let cached = bargePendingRaw
        if userText.isEmpty {
            mergedUserText = cached
        } else if cached.isEmpty {
            mergedUserText = userText
        } else if cached.hasPrefix(userText) || userText.hasPrefix(cached) {
            mergedUserText = cached.count >= userText.count ? cached : userText
        } else {
            mergedUserText = cached + userText
        }
        bargePendingDelta = ""
        bargePendingRaw = ""
        bargeUserText = mergedUserText
        liveText = mergedUserText
        interruptedSpoken = spoken
        didBargeInterrupt = true
        bargeInterruptPeak = peak
        bargeInSpokenText = ""
        lastTranscriptChange = Date()
        turnState = .listening
        DiagReport.send("barge-in reason=\(reason) peak=\(String(format: "%.4f", peak)) text=<\(mergedUserText.prefix(24))>")
        speechPlayer.stop()
        return true
    }

    private func startEchoCorrelationWatchdog(generation: Int) {
        Task { @MainActor in
            var voiceTicks = 0
            var mismatchLogged = false
            while true {
                try? await Task.sleep(nanoseconds: 300_000_000)
                if Task.isCancelled { return }
                guard generation == autoListenGeneration else { return }
                guard voiceMode, autoModeEnabled, turnState == .speaking else { return }
                let mic = voice.micEnvelopeFrames
                let out = speechPlayer.outputEnvelopeFrames()
                // P1-2（v54 任务书）：outputPresent 不是「有帧」，而是「最近输出
                // 帧新鲜且含有效音频」：以麦克风最新帧时刻为同一时间基准的 now
                // （两端同为 hostTime 或同为 Date 时才可比），输出帧须有效振幅
                // 且距 now 不超过 1.5 秒。无有效播放参考时 corr=0 不得判为真人
                // 插话。声学阈值（0.03/0.25/voiceTicks>=2）保持不变
                let basesAligned = !mic.isEmpty
                    && voice.micEnvelopeTimeBaseIsHost == speechPlayer.outputEnvelopeTimeBaseIsHost
                let outputPresent: Bool
                if mic.isEmpty {
                    outputPresent = false
                } else if basesAligned, let micNow = mic.last?.time {
                    // 新鲜度窗口：过期输出帧不能证明当前正在播放
                    outputPresent = out.contains { $0.time >= micNow - 1.5 && $0.rms > 0.001 }
                } else {
                    outputPresent = false
                }
                if !basesAligned {
                    // P0-2（v55 任务书）：hostTime 与 Date 基准不一致时禁止计算
                    // 包络相关性——错位数据的 correlation 无意义，绝不能把
                    // correlation=0 当真人插话依据；置 1（视为不可判定/回声侧），
                    // 并打一次 mismatch 诊断
                    echoCorrelation = 1
                    if !mismatchLogged {
                        mismatchLogged = true
                        DiagReport.send("barge-vad-hosttime-mismatch micHost=\(voice.micEnvelopeTimeBaseIsHost) outHost=\(speechPlayer.outputEnvelopeTimeBaseIsHost)")
                    }
                } else if !voice.micEnvelopeTimeBaseIsHost {
                    // v57（任务书 P0-8）：两端都退回 Date 基准（hostTime 无效）
                    // 时时间对齐不可靠——禁止依赖包络相关性触发声学打断，
                    // correlation 置 1（不可判定/回声侧），文字打断不受影响
                    echoCorrelation = 1
                    if !mismatchLogged {
                        mismatchLogged = true
                        DiagReport.send("barge-vad-timebase-unavailable date-fallback")
                    }
                } else if !outputPresent {
                    echoCorrelation = 0
                    mismatchLogged = false
                } else {
                    echoCorrelation = EchoDetector.correlation(mic: mic, output: out)
                    mismatchLogged = false
                }
                echoWaveCorrelation = EchoDetector.waveCorrelation(
                    mic: voice.micPCMSnapshot(), out: speechPlayer.outputPCMSnapshot())
                // VAD：人声特征 = 电平够大 + 包络不跟随播放（回声的相关度实测 ≥0.33）
                let peak = voice.micProbe.recentPeak
                let userVoice = outputPresent && peak >= 0.03 && echoCorrelation < 0.25
                if !outputPresent, peak >= 0.03 {
                    // 日志区分：无输出（本条）/ 回声（barge-echo-*）/ 疑似真人（barge-vad-interrupt）
                    DiagReport.send("barge-vad-no-output peak=\(String(format: "%.4f", peak))")
                }
                // 句间空档/残响会让 corr 短暂掉到 0，单靠电平会误停朗读。
                // 若当前已识别文字主要是 AI 刚朗读的原文，先不触发 VAD 打断。
                let recentBargeText = (bargeUserText + bargePendingRaw)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if userVoice, !recentBargeText.isEmpty,
                   spokenEchoScore(recentBargeText, spoken: bargeInSpokenText) >= 0.6 {
                    DiagReport.send("barge-vad-blocked-echo peak=\(String(format: "%.4f", peak)) corr=\(String(format: "%.2f", echoCorrelation)) text=<\(recentBargeText.prefix(24))>")
                    voiceTicks = 0
                    continue
                }
                if userVoice { voiceTicks += 1 } else { voiceTicks = 0 }
                if voiceTicks >= 2 {
                    DiagReport.send("barge-vad-interrupt peak=\(String(format: "%.4f", peak)) corr=\(String(format: "%.2f", echoCorrelation))")
                    performBargeIn(reason: "acousticVAD",
                                   spoken: normalizeForEchoFilter(bargeInSpokenText),
                                   userText: bargePendingRaw, peak: peak, generation: generation)
                    return
                }
            }
        }
    }

    /// 朗读打断监听「失聪」自愈：识别器长时间不再输出文字（系统/引擎/网络异常）时
    /// 只重启识别任务（不动音频引擎与朗读播放，朗读不会被打断）。
    /// 有过输出后 12 秒无文字、或从头到尾 20 秒无任何文字才触发，
    /// 每轮监听最多自愈一次，避免朗读安静段落误触发
    private func startBargeStallWatchdog(generation: Int) {
        Task { @MainActor in
            var restarted = false
            while true {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                guard generation == autoListenGeneration else { return }
                guard voiceMode, autoModeEnabled, turnState == .speaking else { return }
                guard !restarted else { return }
                DiagReport.send("barge-tick lvl=\(voice.micProbe.level) peak=\(String(format: "%.4f", voice.micProbe.recentPeak)) corr=\(String(format: "%.2f", echoCorrelation)) wcorr=\(String(format: "%.2f", echoWaveCorrelation)) hadTx=\(bargeHadTx) tx=\(Int(Date().timeIntervalSince(lastBargeTx)))s ago")
                let sinceTx = Date().timeIntervalSince(lastBargeTx)
                let sinceStart = Date().timeIntervalSince(bargeStartedAt)
                let stalled = (bargeHadTx && sinceTx >= 12.0) || (!bargeHadTx && sinceStart >= 20.0)
                guard stalled else { continue }
                restarted = true
                DiagReport.send("barge-stall-restart lvl=\(voice.micProbe.level) hadTx=\(bargeHadTx) silence=\(Int(sinceTx))s")
                lastBargeNorm = ""
                lastBargeRaw = ""
                bargePendingDelta = ""
                bargePendingRaw = ""
                lastBargeTx = Date()
                voice.restartRecognitionTask()
                return
            }
        }
    }

    /// 打断监听回调：增量文字过滤——只有朗读文本之外的新内容才触发打断，
    /// AI 自己的朗读声（哪怕识别得走样）不会被当作你说的话发送出去
    private func handleBargeInTranscript(_ raw: String, generation: Int) {
        guard voiceMode, autoModeEnabled, generation == autoListenGeneration else { return }
        let spoken = normalizeForEchoFilter(bargeInSpokenText)
        let norm = normalizeForEchoFilter(raw)

        // 识别结果是累积的：先算出相对上一次的新增部分
        var normDelta = norm
        var rawDelta = raw
        if !lastBargeNorm.isEmpty {
            if norm.hasPrefix(lastBargeNorm) {
                normDelta = String(norm.dropFirst(lastBargeNorm.count))
            } else if lastBargeNorm.hasPrefix(norm) {
                // 识别器回退了文本：忽略这次输出，避免重复累积
                normDelta = ""
            } else {
                // 识别器修正了前缀（如"今天"→"金天"）：重置 pending，用全量替换，
                // 否则旧逻辑把全量当增量追加，回声分数被重复文字污染
                bargePendingDelta = ""
                bargePendingRaw = ""
                normDelta = norm
            }
        }
        if !lastBargeRaw.isEmpty {
            if raw.hasPrefix(lastBargeRaw) {
                rawDelta = String(raw.dropFirst(lastBargeRaw.count))
            } else if lastBargeRaw.hasPrefix(raw) {
                rawDelta = ""
            } else {
                bargePendingRaw = ""
                rawDelta = raw
            }
        }
        lastBargeNorm = norm
        lastBargeRaw = raw

        if turnState == .speaking {
            // 单字打断词（停/别/等/住）：立即判定，不被"攒够 3 字"挡下
            if normDelta.count == 1, ["停", "别", "等", "住"].contains(normDelta),
               !spoken.contains(normDelta), voice.micProbe.recentPeak >= 0.005 {
                DiagReport.send("barge-interrupt delta=<\(normDelta.prefix(24))> tx=<\(raw.prefix(32))>")
                performBargeIn(reason: "transcriptShortWord", spoken: spoken,
                               userText: rawDelta, peak: voice.micProbe.recentPeak,
                               generation: generation)
                return
            }
            // 声学判定（优先）：麦克风信号跟着扬声器输出走 → 就是朗读回声。
            // 识别器会把很轻的回声拼成朗读原文里没有的词（build 30 实测"的东京"），
            // 只靠文字比对拦不住。
            // build 43 现场补充两道门槛：
            // 1) 播放句间有 1~3 秒空档（TTS 慢时），空档里 corr=0，但上一句的回声
            //    仍会被识别成文字——所以「峰值电平极低 (<0.005)」直接判回声幻觉；
            // 2) corr 在 0.35~0.55 且电平低 (<0.02) 的灰度区也判回声
            //    （v43 实测 corr=0.46 的"过来追"漏过）
            let peak = voice.micProbe.recentPeak
            let wcorr = echoWaveCorrelation
            // 实测数据（v43~v47 现场）：
            //   真人说话时包络相关 0.00~0.24、peak ≥ 0.03
            //   回声时包络相关 0.33~1.00、peak 可达 0.05（v46 "但这个" 0.33/0.0378，
            //   v47 "好有首唐诗唐" 0.49/0.051，"过来追" 0.46）
            // 波形互相关经 VPIO 后失真（回声只有 0.08~0.21），只留作辅助
            let acousticEcho = (echoCorrelation >= 0.30 && peak < 0.05)
                || wcorr >= 0.35
                || (echoCorrelation >= 0.35 && peak < 0.02)
            let quietHallucination = peak < 0.005
            if acousticEcho || quietHallucination {
                if Date().timeIntervalSince(lastBargeDiag) >= 1.0 {
                    lastBargeDiag = Date()
                    DiagReport.send("barge-echo-acoustic wcorr=\(String(format: "%.2f", wcorr)) corr=\(String(format: "%.2f", echoCorrelation)) peak=\(String(format: "%.4f", peak)) lvl=\(voice.micProbe.level) delta=<\(normDelta.prefix(16))>")
                }
                bargePendingDelta = ""
                bargePendingRaw = ""
                return
            }
            // 累积增量文字再判定：识别器常按 1-2 字增量吐字，旧的"过短=回声"规则
            // 会把真人整句逐字吞掉（build 23 实测"今天几号"被吃光）。攒够 3 字
            // 再做三元组重合度判定——真人话与朗读原文重合度近 0，回声高度重合
            bargePendingDelta += normDelta
            bargePendingRaw += rawDelta
            guard bargePendingDelta.count >= 3 else { return }
            let candidate = bargePendingDelta
            let rawCandidate = bargePendingRaw
            // 文字回声判定优先于声学判据。v49 现场：句间空档/残响会让
            // echoCorrelation 掉到 0.16、peak 仍 >=0.03，旧 userVoiceLike 规则
            // 会跳过文字过滤，把朗读原文复读当成用户插话。
            let echoScore = spokenEchoScore(candidate, spoken: spoken)
            if echoScore >= 0.6 {
                if Date().timeIntervalSince(lastBargeDiag) >= 1.0 {
                    lastBargeDiag = Date()
                    DiagReport.send("barge-echo-text score=\(String(format: "%.2f", echoScore)) lvl=\(voice.micProbe.level) peak=\(String(format: "%.4f", peak)) corr=\(String(format: "%.2f", echoCorrelation)) delta=<\(candidate.prefix(16))> tx=<\(raw.prefix(24))>")
                }
                bargePendingDelta = ""
                bargePendingRaw = ""
                return
            }
            DiagReport.send("barge-interrupt delta=<\(candidate.prefix(24))> tx=<\(raw.prefix(32))> corr=\(String(format: "%.2f", echoCorrelation))")
            // 立即停朗读并转入监听：speakingMessageID 置 nil 时 onChange 不会重启监听，
            // 当前识别会话保持不中断，用户可以继续把话说完
            performBargeIn(reason: "transcript", spoken: spoken,
                           userText: rawCandidate, peak: peak, generation: generation)
            return
        }

        // 打断之后：继续累积用户说的话（朗读已停、不再有回声），等停顿后看门狗自动发送
        guard !rawDelta.isEmpty else { return }
        let newText = (bargeUserText + rawDelta).trimmingCharacters(in: .whitespacesAndNewlines)
        if newText != liveText {
            lastTranscriptChange = Date()
        }
        bargeUserText += rawDelta
        liveText = bargeUserText
        if Date().timeIntervalSince(lastBargeDiag) >= 1.0 {
            lastBargeDiag = Date()
            DiagReport.send("barge-user text=<\(bargeUserText.prefix(32))>")
        }
    }

    /// 只保留文字/数字（含中文），用于与朗读文本做模糊比对
    private func normalizeForEchoFilter(_ text: String) -> String {
        String(text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// 判断识别文字是否为朗读回声。四重判据（任一命中即判回声）：
    ///   1) 归一化后完全落在朗读文本里
    ///   2) 三元组重合度 ≥ 0.3
    ///   3) 二字覆盖率 ≥ 0.6（识别器复读朗读内容时会拼出"雨后雨后的雨"这种
    ///      重复片段，三元组对不上，但几乎每个二字都在朗读原文里）
    ///   4) 最长公共子串 ≥3 字且占识别文字一半以上
    /// 调用方已把增量累积到 ≥3 字（单字打断词除外）——build 23 实测 AEC 生效后
    /// 识别器仍按 1-2 字增量吐字，旧"过短=回声"规则会把真人整句逐字吞掉
    private func looksLikeEcho(_ text: String, spoken: String) -> Bool {
        let delta = normalizeForEchoFilter(text)
        let ref = normalizeForEchoFilter(spoken)
        guard !delta.isEmpty else { return true }
        guard !ref.isEmpty else { return false }
        if ref.contains(delta) { return true }
        guard delta.count >= 3 else { return true }
        // 阈值 0.3：真机实测走样回声的三元组重合度约 0.43；
        // 真实人话与朗读文本重合度通常接近 0，0.3 不会误伤
        if gramOverlap(delta, ref) >= 0.3 { return true }
        if bigramCoverage(delta, ref) >= 0.6 { return true }
        let lcs = longestCommonSubstring(delta, ref)
        if lcs >= 3, Double(lcs) / Double(delta.count) >= 0.5 { return true }
        return false
    }

    /// 返回识别文字主要是 AI 朗读回声的置信度（0...1）。
    /// 与 looksLikeEcho 的布尔判据不同，这里供最终发送和 VAD 打断使用：
    /// 句间空档会让包络相关性短暂归零，残响电平也可能很高，单靠声学证据
    /// 无法区分"真人复读了 AI 的话"和"麦克风拾到 AI 回声"。
    private func spokenEchoScore(_ text: String, spoken: String) -> Double {
        let delta = normalizeForEchoFilter(text)
        let ref = normalizeForEchoFilter(spoken)
        guard !delta.isEmpty, !ref.isEmpty else { return 0 }
        if delta.count >= 3, ref.contains(delta) { return 1 }
        guard delta.count >= 3 else { return 0 }
        let gram = gramOverlap(delta, ref)
        let bigram = bigramCoverage(delta, ref)
        let lcs = Double(longestCommonSubstring(delta, ref)) / Double(delta.count)
        return max(gram, bigram, lcs)
    }

    /// 二字覆盖率：a 的每个 2 字片段出现在 b 中的比例
    private func bigramCoverage(_ a: String, _ b: String) -> Double {
        let chars = Array(a)
        guard chars.count >= 2, !b.isEmpty else { return 0 }
        var hits = 0
        var total = 0
        for index in 0...(chars.count - 2) {
            total += 1
            let gram = String(chars[index]) + String(chars[index + 1])
            if b.contains(gram) { hits += 1 }
        }
        guard total > 0 else { return 0 }
        return Double(hits) / Double(total)
    }

    /// 最长公共子串长度（按字符计）
    private func longestCommonSubstring(_ a: String, _ b: String) -> Int {
        let x = Array(a)
        let y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var previous = Array(repeating: 0, count: y.count + 1)
        var best = 0
        for i in 1...x.count {
            var current = Array(repeating: 0, count: y.count + 1)
            for j in 1...y.count {
                if x[i - 1] == y[j - 1] {
                    current[j] = previous[j - 1] + 1
                    if current[j] > best { best = current[j] }
                }
            }
            previous = current
        }
        return best
    }

    /// 三元组重合度：a 的每 3 字片段出现在 b 中的比例
    private func gramOverlap(_ a: String, _ b: String) -> Double {
        guard a.count >= 3, !b.isEmpty else { return 0 }
        var hits = 0
        var total = 0
        var start = a.startIndex
        while let end = a.index(start, offsetBy: 3, limitedBy: a.endIndex) {
            total += 1
            if b.contains(String(a[start..<end])) { hits += 1 }
            start = a.index(after: start)
        }
        guard total > 0 else { return 0 }
        return Double(hits) / Double(total)
    }

    private func handleStreamStateChanged(_ newValue: String?) {
        guard voiceMode, turnState == .thinking, newValue == nil else { return }
        if let conv = chat.conversation(with: conversationID),
           let last = conv.messages.last,
           last.role == .assistant,
           !last.content.isEmpty,
           !last.isError {
            let cleaned = SpeechPlayer.cleanForSpeech(last.content)
            if !cleaned.isEmpty {
                turnState = .speaking
                bargeInSpokenText = cleaned
                bargeUserText = ""
                interruptedSpoken = ""
                didBargeInterrupt = false
                lastBargeNorm = ""
                lastBargeRaw = ""
                bargePendingDelta = ""
                bargePendingRaw = ""
                if autoModeEnabled {
                    DiagReport.send("barge-begin chars=\(cleaned.count)")
                    startBargeInListening()
                }
                // 自动模式：朗读经拾音引擎播放（扬声器输出），VPIO 由此拿到播放
                // 参考信号做回声消除，朗读期间可实时语音打断
                speechPlayer.toggleSpeak(last.content, messageID: last.id,
                                         keepAudioSession: autoModeEnabled,
                                         sharedEngine: voice.playbackEngine())
                return
            }
        }
        restartListening()
    }

    private func exitVoiceMode() {
        voiceMode = false
        turnState = .idle
        isHolding = false
        autoListenGeneration += 1
        voice.stop()
        speechPlayer.stop()
    }

    // MARK: - 按住说话

    private var holdToTalkGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !isHolding {
                    isHolding = true
                    holdCancel = false
                    holdStartY = value.startLocation.y
                    holdStartDate = Date()
                    startHoldRecording()
                }
                holdCancel = (holdStartY - value.location.y) > 60
            }
            .onEnded { _ in
                finishHoldRecording()
            }
    }

    private func startHoldRecording() {
        liveText = ""
        // 朗读中按住按钮：立即打断朗读
        if speechPlayer.speakingMessageID != nil {
            speechPlayer.stop()
        }
        Task {
            let ok = await voice.requestPermission()
            guard ok else {
                await MainActor.run {
                    chat.errorMessage = voice.errorMessage ?? "无法使用语音识别。"
                    isHolding = false
                }
                return
            }
            await voice.start(onTranscript: { text in
                liveText = text
            })
        }
    }

    private func finishHoldRecording() {
        guard isHolding else { return }
        let duration = Date().timeIntervalSince(holdStartDate)
        isHolding = false

        if holdCancel {
            voice.stop()
            liveText = ""
            if voiceMode { turnState = .ready }
            return
        }

        let tapDuration = duration
        Task {
            // 等待最终识别结果，确保松开手指后发送完整文本
            let finalText = await voice.stopAndWaitFinal()
            let text = (finalText.isEmpty ? liveText : finalText)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // 轻点（几乎没按住）显示“按住说话”按钮
            if tapDuration < 0.35 && text.isEmpty {
                startVoiceMode()
                return
            }
            let attachments = pendingAttachments
            guard !text.isEmpty || !attachments.isEmpty else {
                chat.errorMessage = "没有听到声音，按住麦克风按钮说话。"
                if voiceMode { turnState = .ready }
                return
            }

            if chat.send(text: text, attachments: attachments, in: conversationID) {
                draft = ""
                pendingAttachments = []
                liveText = ""
                // 进入回合制：思考 → 外放自动朗读 → 读完自动继续听
                if chat.isStreaming {
                    voiceMode = true
                    turnState = .thinking
                }
            }
        }
    }

    private var holdRecordingPanel: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: holdCancel ? "arrow.up.circle.fill" : "waveform")
                    .foregroundStyle(holdCancel ? Color.red : Color.accentColor)
                Text(holdCancel ? "松开取消发送" : "松开发送 · 上滑取消")
                    .font(.subheadline)
                    .foregroundStyle(holdCancel ? Color.red : Color.secondary)
            }
            Group {
                if liveText.isEmpty {
                    Text("请说话…")
                        .foregroundStyle(Color.secondary)
                } else {
                    Text(liveText)
                        .foregroundStyle(Color.primary)
                }
            }
            .font(.callout)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(holdCancel ? Color.red.opacity(0.08) : Color.accentColor.opacity(0.06))
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        Task {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess { url.stopAccessingSecurityScopedResource() }
            }
            do {
                var text = try FileTextExtractor.extractText(from: url)
                let name = url.lastPathComponent
                let maxChars = 30000
                var truncated = false
                if text.count > maxChars {
                    text = String(text.prefix(maxChars))
                    truncated = true
                }
                guard !text.isEmpty else {
                    await MainActor.run {
                        chat.errorMessage = "「\(name)」没有可提取的文字。"
                    }
                    return
                }
                let block = "【文件：\(name)\(truncated ? "，内容过长已截断" : "")】\n\(text)\n【文件结束】"
                await MainActor.run {
                    draft = draft.isEmpty ? block : block + "\n\n" + draft
                }
            } catch {
                await MainActor.run {
                    chat.errorMessage = "文件读取失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.25)) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

