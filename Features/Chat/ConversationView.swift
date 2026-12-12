import Foundation
import SwiftUI

struct ConversationView: View {
    let conversationID: String

    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var settings: SettingsStore

    @State private var draft = ""
    @FocusState private var inputFocused: Bool

    private var conversation: Conversation? {
        chat.conversation(with: conversationID)
    }

    private var provider: ProviderProfile? {
        settings.settings.activeProvider
    }

    var body: some View {
        VStack(spacing: 0) {
            content
            Divider()
            inputBar
        }
        .navigationTitle(conversation?.title ?? "对话")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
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
                        LazyVStack(spacing: 14) {
                            ForEach(conversation.messages) { message in
                                MessageBubble(message: message)
                                    .id(message.id)
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("bottom")
                        }
                        .padding(16)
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
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 42))
                .foregroundStyle(Color.accentColor)
            Text("开始新的对话")
                .font(.title3)
                .fontWeight(.semibold)
            if let provider {
                Text("\(provider.name) · \(provider.model)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("输入问题后会自动生成回复，支持 Markdown 与代码块。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("输入消息…", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($inputFocused)
                .padding(8)
                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 12))

            if chat.streamingConversationID == conversationID {
                Button {
                    chat.stopStreaming()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 34))
                }
                .buttonStyle(.plain)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || chat.isStreaming)
            }
        }
        .padding(12)
        .background(.thinMaterial)
    }

    private func send() {
        chat.send(text: draft, in: conversationID)
        draft = ""
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.25)) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}


