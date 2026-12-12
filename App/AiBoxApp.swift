import Foundation
import SwiftUI

@main
struct AiBoxApp: App {
    @StateObject private var chat = ChatStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(chat)
                .environmentObject(SettingsStore.shared)
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            ChatTabView()
                .tabItem {
                    Label("对话", systemImage: "bubble.left.and.bubble.right")
                }
            SettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
        }
    }
}

struct ChatTabView: View {
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            ConversationListView(path: $path)
                .navigationDestination(for: String.self) { conversationID in
                    ConversationView(conversationID: conversationID)
                }
        }
    }
}

