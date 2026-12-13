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

enum AppRoute: Hashable {
    case conversation(String)
    case settings
}

struct RootView: View {
    @State private var path: [AppRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            ConversationListView(path: $path)
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .conversation(let conversationID):
                        ConversationView(conversationID: conversationID)
                    case .settings:
                        SettingsView()
                    }
                }
        }
    }
}

