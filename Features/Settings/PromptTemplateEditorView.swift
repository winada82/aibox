import Foundation
import SwiftUI

/// 提示词模板编辑（新增 / 修改）
struct PromptTemplateEditorView: View {
    let template: PromptTemplate?

    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var content: String

    init(template: PromptTemplate?) {
        self.template = template
        _name = State(initialValue: template?.name ?? "")
        _content = State(initialValue: template?.content ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("名称，如：英语老师", text: $name)
                    TextField("提示词内容", text: $content, axis: .vertical)
                        .lineLimit(4...12)
                }

                Section {
                    Text("保存后，在聊天页右上角菜单 →「提示词模板」中一键插入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(template == nil ? "添加模板" : "编辑模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(
                            name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                }
            }
        }
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = template {
            settings.updatePromptTemplate(PromptTemplate(id: existing.id, name: trimmedName, content: trimmedContent))
        } else {
            settings.addPromptTemplate(PromptTemplate(name: trimmedName, content: trimmedContent))
        }
        dismiss()
    }
}