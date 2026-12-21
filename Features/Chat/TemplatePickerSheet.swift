import Foundation
import SwiftUI

/// 聊天页提示词模板选择：点按插入输入框
struct TemplatePickerSheet: View {
    var onInsert: (PromptTemplate) -> Void

    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    private var filtered: [PromptTemplate] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return settings.settings.promptTemplates }
        return settings.settings.promptTemplates.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.content.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if settings.settings.promptTemplates.isEmpty {
                    Text("还没有模板。到 设置 → 提示词模板 添加常用的角色卡或提示词。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    TextField("搜索模板", text: $filter)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    ForEach(filtered) { template in
                        Button {
                            onInsert(template)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(template.name)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(template.content)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .buttonStyle(BouncyButtonStyle(scale: 0.97))
                    }

                    if filtered.isEmpty {
                        Text("没有匹配的模板")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("提示词模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
