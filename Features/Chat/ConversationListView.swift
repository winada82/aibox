import Foundation
import SwiftUI

struct ConversationListView: View {
    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var settings: SettingsStore
    @Binding var path: [AppRoute]

    @State private var renameTarget: Conversation?

    var body: some View {
        List {
            ForEach(chat.conversations) { conversation in
                Button {
                    path.append(.conversation(conversation.id))
                } label: {
                    row(conversation)
                }
                .buttonStyle(BouncyButtonStyle(scale: 0.98))
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        chat.deleteConversation(conversation.id)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    Button {
                        renameTarget = conversation
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                    .tint(.blue)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("对话")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    path.append(.settings)
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(BouncyButtonStyle(scale: 0.85))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    let conversation = chat.createConversation()
                    path.append(.conversation(conversation.id))
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(BouncyButtonStyle(scale: 0.85))
            }
        }
        .safeAreaInset(edge: .bottom) {
            activeProviderBar
        }
        .sheet(item: $renameTarget) { conversation in
            RenameSheet(conversation: conversation)
        }
    }

    private func row(_ conversation: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(conversation.title)
                .font(.headline)
                .lineLimit(1)
            Text(preview(conversation))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(conversation.updatedAt, style: .relative)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func preview(_ conversation: Conversation) -> String {
        guard let last = conversation.messages.last, !last.content.isEmpty else {
            return "暂无消息"
        }
        let clean = last.content.replacingOccurrences(of: "\n", with: " ")
        let text = String(clean.prefix(60))
        return (last.role == .user ? "你：" : "AI：") + text
    }

    private var activeProviderBar: some View {
        HStack(spacing: 8) {
            if let provider = settings.settings.activeProvider {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                Text("\(provider.name) · \(provider.model)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if settings.apiKey(for: provider).isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("未配置 API Key")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } else {
                Text("尚未配置服务商，请到「设置」添加")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.thinMaterial)
    }
}

struct RenameSheet: View {
    let conversation: Conversation
    @EnvironmentObject private var chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var title: String

    init(conversation: Conversation) {
        self.conversation = conversation
        _title = State(initialValue: conversation.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("对话标题", text: $title)
            }
            .navigationTitle("重命名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        chat.renameConversation(conversation.id, title: title)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}


