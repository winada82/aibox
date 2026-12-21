import Foundation
import SwiftUI

struct ModelPickerSheet: View {
    let conversationID: String

    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    @State private var fetchedModels: [String] = []
    @State private var fetching = false
    @State private var fetchError: String?
    @State private var modelFilter = ""
    @State private var customModel = ""

    private var provider: ProviderProfile? {
        settings.settings.activeProvider
    }

    private var currentModel: String {
        chat.activeModel(for: conversationID)
    }

    private var filteredModels: [String] {
        let query = modelFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return fetchedModels }
        return fetchedModels.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("当前服务商") {
                    if let provider {
                        Text(provider.name)
                        Text(provider.baseURL)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("未配置服务商")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("当前模型") {
                    Text(currentModel)
                        .font(.body.monospaced())
                    if let conversation = chat.conversation(with: conversationID),
                       let override = conversation.modelOverride, !override.isEmpty {
                        Text("已覆盖服务商默认模型")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let provider, !provider.availableModels.isEmpty {
                    Section("模型库") {
                        Text("来自服务商设置里多选添加的模型。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(provider.availableModels, id: \.self) { option in
                            Button {
                                chat.setModel(option, for: conversationID)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(option)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer()
                                    if option == currentModel {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(BouncyButtonStyle(scale: 0.97))
                        }
                    }
                }

                Section("获取模型列表") {
                    Button {
                        fetchModels()
                    } label: {
                        if fetching {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("获取中…")
                            }
                        } else {
                            Label("获取模型", systemImage: "arrow.down.circle")
                        }
                    }
                    .disabled(fetching || (provider?.baseURL.isEmpty ?? true))

                    if let fetchError {
                        Text(fetchError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if !fetchedModels.isEmpty {
                        TextField("搜索模型", text: $modelFilter)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        ForEach(filteredModels, id: \.self) { option in
                            Button {
                                chat.setModel(option, for: conversationID)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(option)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer()
                                    if option == currentModel {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(BouncyButtonStyle(scale: 0.97))
                        }

                        if filteredModels.isEmpty {
                            Text("没有匹配的模型")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        chat.setModel(nil, for: conversationID)
                        dismiss()
                    } label: {
                        Label("恢复服务商默认模型", systemImage: "arrow.uturn.backward")
                    }
                }

                Section("自定义模型") {
                    TextField("手动输入模型名称", text: $customModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("保存并使用") {
                        let trimmed = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        chat.setModel(trimmed, for: conversationID)
                        dismiss()
                    }
                    .disabled(customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .font(.callout)
                }

                Section {
                    Text("模型列表来自服务商的 /models 接口；选择后仅用于本对话。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("选择模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                // 模型库为空时自动拉取一次服务端 /models，打开即能切换
                if let provider, provider.availableModels.isEmpty,
                   fetchedModels.isEmpty, !fetching {
                    fetchModels()
                }
            }
        }
    }

    private func fetchModels() {
        fetchError = nil
        fetchedModels = []
        modelFilter = ""
        Task { await loadModels() }
    }

    @MainActor
    private func loadModels() async {
        guard let provider else { return }
        fetching = true
        defer { fetching = false }
        do {
            let apiKey = settings.apiKey(for: provider)
            let models = try await AIService.fetchModels(baseURL: provider.baseURL, apiKey: apiKey)
            fetchedModels = models
            if models.isEmpty {
                fetchError = "接口返回的模型列表为空"
            }
        } catch {
            fetchError = error.localizedDescription
        }
    }
}
