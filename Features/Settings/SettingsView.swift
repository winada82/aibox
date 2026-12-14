import Foundation
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject private var speech = SpeechPlayer.shared
    @State private var showingAdd = false
    @State private var editingProvider: ProviderProfile?
    @State private var editingTemplate: PromptTemplate?
    @State private var showingTemplateAdd = false

    var body: some View {
        Form {
            providerSection
            parametersSection
            voiceSection
            systemPromptSection
            promptTemplateSection
            aboutSection
        }
        .navigationTitle("设置")
        .sheet(isPresented: $showingAdd) {
            ProviderEditorView(mode: .add)
        }
        .sheet(item: $editingProvider) { provider in
            ProviderEditorView(mode: .edit(provider))
        }
        .sheet(item: $editingTemplate) { template in
            PromptTemplateEditorView(template: template)
        }
        .sheet(isPresented: $showingTemplateAdd) {
            PromptTemplateEditorView(template: nil)
        }
    }

    private var providerSection: some View {
        Section("服务商") {
            ForEach(settings.settings.providers) { provider in
                Button {
                    settings.setActive(provider.id)
                } label: {
                    providerRow(provider)
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        settings.deleteProvider(provider.id)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    Button {
                        editingProvider = provider
                    } label: {
                        Label("编辑", systemImage: "pencil")
                    }
                    .tint(.blue)
                }
            }

            Button {
                showingAdd = true
            } label: {
                Label("添加服务商", systemImage: "plus")
            }
        }
    }

    private func providerRow(_ provider: ProviderProfile) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(provider.name)
                Text(provider.availableModels.isEmpty
                     ? provider.model
                     : "\(provider.model) · 模型库 \(provider.availableModels.count) 个")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(provider.baseURL)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
            if provider.id == settings.settings.activeProviderID {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.accentColor)
            }
            if settings.apiKey(for: provider).isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .contentShape(Rectangle())
    }

    private var parametersSection: some View {
        Section("对话参数") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Temperature（随机性）")
                    Spacer()
                    Text(String(format: "%.1f", settings.settings.temperature))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $settings.settings.temperature, in: 0...2, step: 0.1)
                HStack {
                    Text("0")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("2")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var voiceSection: some View {
        Section("朗读音色") {
            Picker("引擎", selection: $settings.settings.ttsEngine) {
                Text("豆包级·自部署").tag("cosyvoice")
                Text("千问 Qwen3-TTS·自部署").tag("qwen3")
                Text("神经网络·自然（需网络）").tag("edge")
                Text("系统语音·离线").tag("system")
            }
            .onChange(of: settings.settings.ttsEngine) { _, newValue in
                // 切换引擎时，若当前音色不属于该引擎则自动换成默认音色
                if newValue == "cosyvoice",
                   !CosyVoiceTTS.voiceOptions.contains(where: { $0.id == settings.settings.ttsVoice }) {
                    settings.settings.ttsVoice = "zh_playful"
                } else if newValue == "qwen3",
                          !QwenTTS.voiceOptions.contains(where: { $0.id == settings.settings.ttsVoice }) {
                    settings.settings.ttsVoice = "serena"
                } else if newValue == "edge",
                          !EdgeTTS.voiceOptions.contains(where: { $0.id == settings.settings.ttsVoice }) {
                    settings.settings.ttsVoice = "zh-CN-XiaoxiaoNeural"
                }
                settings.persist()
            }
            if settings.settings.ttsEngine == "edge" {
                Picker("音色", selection: $settings.settings.ttsVoice) {
                    ForEach(EdgeTTS.voiceOptions) { option in
                        Text(option.name).tag(option.id)
                    }
                }
                .onChange(of: settings.settings.ttsVoice) { _, _ in
                    settings.persist()
                }
                Text("微软 Edge 神经网络音色，接近真人；网络异常时自动回退系统语音。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if settings.settings.ttsEngine == "cosyvoice" {
                TextField("留空则使用 https://fuxina.com:9102", text: $settings.settings.ttsServerURL)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .onChange(of: settings.settings.ttsServerURL) { _, _ in
                        settings.persist()
                    }
                Picker("音色", selection: $settings.settings.ttsVoice) {
                    ForEach(CosyVoiceTTS.voiceOptions) { option in
                        Text(option.name).tag(option.id)
                    }
                }
                .onChange(of: settings.settings.ttsVoice) { _, _ in
                    settings.persist()
                }
                Button {
                    if speech.speakingMessageID == "tts-preview" {
                        speech.stop()
                    } else {
                        speech.toggleSpeak("你好，这是试听。", messageID: "tts-preview")
                    }
                } label: {
                    if speech.speakingMessageID == "tts-preview" {
                        HStack(spacing: 6) {
                            ProgressView()
                                .scaleEffect(0.7)
                            Text("合成中，点按停止")
                                .font(.footnote)
                        }
                    } else {
                        Label("试听", systemImage: "speaker.wave.2.fill")
                            .font(.footnote)
                    }
                }
                Text("默认连接 https://fuxina.com:9102 上的自建 CosyVoice2 服务，音质接近豆包；也可填自己的服务地址。服务不可用时自动回退系统语音。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ttsDiagBlock
            }
            if settings.settings.ttsEngine == "qwen3" {
                TextField("留空则使用 https://fuxina.com:9103", text: $settings.settings.ttsServerURLQwen)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .onChange(of: settings.settings.ttsServerURLQwen) { _, _ in
                        settings.persist()
                    }
                Picker("音色", selection: $settings.settings.ttsVoice) {
                    ForEach(QwenTTS.voiceOptions) { option in
                        Text(option.name).tag(option.id)
                    }
                }
                .onChange(of: settings.settings.ttsVoice) { _, _ in
                    settings.persist()
                }
                Button {
                    if speech.speakingMessageID == "tts-preview" {
                        speech.stop()
                    } else {
                        speech.toggleSpeak("你好，这是试听。", messageID: "tts-preview")
                    }
                } label: {
                    if speech.speakingMessageID == "tts-preview" {
                        HStack(spacing: 6) {
                            ProgressView()
                                .scaleEffect(0.7)
                            Text("合成中，点按停止")
                                .font(.footnote)
                        }
                    } else {
                        Label("试听", systemImage: "speaker.wave.2.fill")
                            .font(.footnote)
                    }
                }
                Text("默认连接 https://fuxina.com:9103 上的自建 Qwen3-TTS-0.6B 服务（9 个内置音色）；也可填自己的服务地址。服务不可用时自动回退系统语音。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ttsDiagBlock
            }
        }
    }

    /// 朗读诊断信息 + 扬声器自检（两个 TTS 引擎区块共用）
    private var ttsDiagBlock: some View {
        Group {
            if !speech.lastDiag.isEmpty {
                Text(speech.lastDiag)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button {
                speech.runSpeakerSelfTest()
            } label: {
                Label("扬声器自检", systemImage: "speaker.wave.2.circle")
                    .font(.footnote)
            }
        }
    }

    private var systemPromptSection: some View {
        Section("系统提示词") {
            TextField("例如：你是一个简洁、专业的中文助手", text: $settings.settings.globalSystemPrompt, axis: .vertical)
                .lineLimit(2...6)
            Text("会作为每次请求的 system prompt 发送。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var promptTemplateSection: some View {
        Section("提示词模板") {
            if settings.settings.promptTemplates.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("还没有模板。添加常用提示词后，聊天页右上角菜单 →「提示词模板」可一键插入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("添加 3 个示例模板") {
                        settings.addPromptTemplate(PromptTemplate(name: "英语老师", content: "你是一位资深英语老师。用中文讲解语法和用法，多给出贴近生活的例句；我表达有误时，温和地纠正并解释。"))
                        settings.addPromptTemplate(PromptTemplate(name: "代码审查", content: "你是一位资深软件工程师。审查我给出的代码：指出潜在 bug、性能问题和改进建议，按重要程度排序，并给出修改后的代码示例。"))
                        settings.addPromptTemplate(PromptTemplate(name: "中英互译", content: "你是一位专业翻译。把输入内容在中文和英文之间互译：保持原意和语气，术语准确，必要时在括号里注释说明。只输出译文。"))
                    }
                    .font(.footnote)
                }
            } else {
                ForEach(settings.settings.promptTemplates) { template in
                    Button {
                        editingTemplate = template
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(template.name)
                            Text(template.content)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            settings.deletePromptTemplate(template.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            editingTemplate = template
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                }
            }

            Button {
                showingTemplateAdd = true
            } label: {
                Label("添加模板", systemImage: "plus")
            }
        }
    }

    private var aboutSection: some View {
        Section("关于") {
            Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")（构建 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?")）")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("API Key 存放在 iOS 钥匙串中，对话与设置保存在本机。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("协议：OpenAI 兼容的 /chat/completions，响应以 SSE 流式返回。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct ProviderEditorView: View {
    enum Mode {
        case add
        case edit(ProviderProfile)
    }

    let mode: Mode

    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var baseURL: String
    @State private var model: String
    @State private var apiKey = ""
    @State private var fetchingModels = false
    @State private var fetchedModels: [String] = []
    @State private var fetchError: String?
    @State private var modelFilter = ""
    @State private var selectedModels: Set<String> = []
    @State private var availableModels: [String] = []
    @State private var testingConnection = false
    @State private var connectionMessage: String?
    @State private var connectionSuccess: Bool?

    init(mode: Mode) {
        self.mode = mode
        if case .edit(let profile) = mode {
            _name = State(initialValue: profile.name)
            _baseURL = State(initialValue: profile.baseURL)
            _model = State(initialValue: profile.model)
            _availableModels = State(initialValue: profile.availableModels)
        } else {
            _name = State(initialValue: "")
            _baseURL = State(initialValue: "")
            _model = State(initialValue: "")
            _availableModels = State(initialValue: [])
        }
    }

    private var isAdd: Bool {
        if case .add = mode { return true }
        return false
    }

    private var existing: ProviderProfile? {
        if case .edit(let profile) = mode { return profile }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if isAdd {
                    Section("快速选择") {
                        ForEach(providerPresets) { preset in
                            Button {
                                applyPreset(preset)
                            } label: {
                                HStack {
                                    Text(preset.name)
                                    Spacer()
                                    Text(preset.model)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }

                Section("基本信息") {
                    TextField("名称", text: $name)
                    TextField("接口地址（Base URL）", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                Section("API Key") {
                    SecureField(isAdd ? "粘贴 API Key" : "留空则保持不变", text: $apiKey)
                    Text("Key 会保存到钥匙串，不会写进项目文件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        Task { await runConnectionTest() }
                    } label: {
                        if testingConnection {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("测试中…")
                            }
                        } else {
                            Label("测试连接", systemImage: "dot.radiowaves.right")
                        }
                    }
                    .disabled(testingConnection)

                    if let connectionMessage {
                        Text(connectionMessage)
                            .font(.caption)
                            .foregroundStyle(connectionSuccess == true ? Color.green : Color.red)
                    }
                }

                Section("模型") {
                    HStack(spacing: 8) {
                        TextField("模型名称", text: $model)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            fetchModelsFromAPI()
                        } label: {
                            if fetchingModels {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Label("获取模型", systemImage: "arrow.down.circle")
                                    .font(.footnote)
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(fetchingModels || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let fetchError {
                        Text(fetchError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if !fetchedModels.isEmpty {
                        Text("共 \(fetchedModels.count) 个模型 · 点按可多选")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        TextField("搜索模型", text: $modelFilter)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        ForEach(filteredModels, id: \.self) { option in
                            Button {
                                toggleSelection(option)
                                // 点选即设为该服务商的模型：保存按钮不再因模型名称为空而置灰
                                model = option
                            } label: {
                                HStack {
                                    Text(option)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer()
                                    if selectedModels.contains(option) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                    } else {
                                        Image(systemName: "circle")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }

                        if filteredModels.isEmpty {
                            Text("没有匹配的模型")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if !selectedModels.isEmpty {
                            HStack {
                                Text("已选 \(selectedModels.count) 个")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("添加到模型库") {
                                    addSelectedToLibrary()
                                }
                                .font(.caption)
                                .fontWeight(.semibold)
                                Button("设为默认") {
                                    if let first = selectedModels.sorted().first {
                                        model = first
                                    }
                                }
                                .font(.caption)
                                Button("清空") {
                                    selectedModels = []
                                }
                                .font(.caption)
                            }
                        }
                    }

                    Text("点击「获取模型」会请求 /models，点按可多选；也可以手动填写模型名称。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("模型库（\(availableModels.count)）") {
                    if availableModels.isEmpty {
                        Text("还没有模型。可在上方获取模型后多选添加。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(availableModels, id: \.self) { option in
                            HStack {
                                Text(option)
                                    .font(.callout)
                                    .lineLimit(1)
                                Spacer()
                                if option == model {
                                    Text("默认")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Button {
                                    removeAvailableModel(option)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.red)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                Section {
                    Text("任何 OpenAI 兼容接口都可使用：OpenAI、DeepSeek、Kimi、智谱、SiliconFlow、OpenRouter、Ollama 等。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(isAdd ? "添加服务商" : "编辑服务商")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(
                            name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                }
            }
        }
    }

    private var effectiveAPIKey: String {
        let typed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if let existing { return settings.apiKey(for: existing) }
        return ""
    }

    /// 连通性测试：先试 /models，失败再试真实对话接口
    @MainActor
    private func runConnectionTest() async {
        testingConnection = true
        connectionMessage = nil
        defer { testingConnection = false }

        do {
            let models = try await AIService.fetchModels(baseURL: baseURL, apiKey: effectiveAPIKey)
            connectionSuccess = true
            connectionMessage = "连接成功：模型接口正常，共 \(models.count) 个模型"
            return
        } catch {
            let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedModel.isEmpty else {
                connectionSuccess = false
                connectionMessage = "连接失败：\(error.localizedDescription)"
                return
            }
            do {
                let url = try AIService.completionsURL(baseURL: baseURL)
                let payload = ChatPayload(
                    model: trimmedModel,
                    messages: [ChatPayload.Message(role: "user", content: "ping")],
                    temperature: 0
                )
                _ = try await AIService.chatOnce(url: url, apiKey: effectiveAPIKey, payload: payload)
                connectionSuccess = true
                connectionMessage = "连接成功：对话接口正常"
            } catch {
                connectionSuccess = false
                connectionMessage = "连接失败：\(error.localizedDescription)"
            }
        }
    }

    private var filteredModels: [String] {
        let query = modelFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return fetchedModels }
        return fetchedModels.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    private func fetchModelsFromAPI() {
        fetchError = nil
        fetchedModels = []
        modelFilter = ""
        selectedModels = []
        Task { await loadModels() }
    }

    private func toggleSelection(_ option: String) {
        if selectedModels.contains(option) {
            selectedModels.remove(option)
        } else {
            selectedModels.insert(option)
        }
    }

    private func addSelectedToLibrary() {
        for option in selectedModels.sorted() where !availableModels.contains(option) {
            availableModels.append(option)
        }
        selectedModels = []
    }

    private func removeAvailableModel(_ option: String) {
        availableModels.removeAll { $0 == option }
    }

    @MainActor
    private func loadModels() async {
        fetchingModels = true
        defer { fetchingModels = false }

        do {
            let models = try await AIService.fetchModels(baseURL: baseURL, apiKey: effectiveAPIKey)
            fetchedModels = models
            if models.isEmpty {
                fetchError = "接口返回的模型列表为空"
            }
        } catch {
            fetchError = error.localizedDescription
        }
    }

    private func applyPreset(_ preset: ProviderPreset) {
        name = preset.name
        baseURL = preset.baseURL
        model = preset.model
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)

        if let existing {
            let updated = ProviderProfile(
                id: existing.id,
                name: trimmedName,
                baseURL: trimmedBase,
                model: trimmedModel,
                availableModels: availableModels
            )
            settings.updateProvider(updated, newAPIKey: apiKey)
        } else {
            let profile = ProviderProfile(name: trimmedName, baseURL: trimmedBase, model: trimmedModel, availableModels: availableModels)
            settings.addProvider(profile, apiKey: apiKey)
        }
        dismiss()
    }
}





