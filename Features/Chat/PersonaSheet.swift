import Foundation
import SwiftUI

/// 会话人设（每会话独立 system prompt）
struct PersonaSheet: View {
    let conversationID: String

    @EnvironmentObject private var chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            Form {
                Section("会话人设（System Prompt）") {
                    TextField("例如：你是一位资深英语老师，用中文讲解语法，多举例…。", text: $text, axis: .vertical)
                        .lineLimit(3...10)
                    Text("只作用于当前会话；留空则使用设置里的全局系统提示词。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button(role: .destructive) {
                        chat.setSystemPrompt("", for: conversationID)
                        dismiss()
                    } label: {
                        Label("清除人设，恢复全局提示词", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("会话人设")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        chat.setSystemPrompt(text, for: conversationID)
                        dismiss()
                    }
                }
            }
            .onAppear {
                if !loaded {
                    text = chat.conversation(with: conversationID)?.systemPrompt ?? ""
                    loaded = true
                }
            }
        }
    }
}