import Foundation
import SwiftUI

@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    @Published var settings: AppSettings

    private let defaultsKey = "aibox.settings.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = decoded
        } else {
            settings = AppSettings.makeDefault()
            persist()
        }
        if settings.activeProvider == nil {
            settings.activeProviderID = settings.providers.first?.id ?? ""
        }
    }

    func persist() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    func apiKey(for provider: ProviderProfile) -> String {
        Keychain.read(Keychain.key(forProvider: provider.id)) ?? ""
    }

    func saveAPIKey(_ key: String, for providerID: String) {
        Keychain.save(key, for: Keychain.key(forProvider: providerID))
    }

    func setActive(_ providerID: String) {
        settings.activeProviderID = providerID
        persist()
    }

    func addProvider(_ profile: ProviderProfile, apiKey: String) {
        settings.providers.append(profile)
        if settings.providers.count == 1 {
            settings.activeProviderID = profile.id
        }
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            saveAPIKey(trimmed, for: profile.id)
        }
        persist()
    }

    func updateProvider(_ profile: ProviderProfile, newAPIKey: String?) {
        guard let idx = settings.providers.firstIndex(where: { $0.id == profile.id }) else { return }
        settings.providers[idx] = profile
        if let key = newAPIKey {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                saveAPIKey(trimmed, for: profile.id)
            }
        }
        persist()
    }

    // MARK: - 提示词模板

    func addPromptTemplate(_ template: PromptTemplate) {
        settings.promptTemplates.append(template)
        persist()
    }

    func updatePromptTemplate(_ template: PromptTemplate) {
        guard let idx = settings.promptTemplates.firstIndex(where: { $0.id == template.id }) else { return }
        settings.promptTemplates[idx] = template
        persist()
    }

    func deletePromptTemplate(_ id: String) {
        settings.promptTemplates.removeAll { $0.id == id }
        persist()
    }

    func deleteProvider(_ providerID: String) {
        settings.providers.removeAll { $0.id == providerID }
        Keychain.delete(Keychain.key(forProvider: providerID))
        if settings.activeProviderID == providerID {
            settings.activeProviderID = settings.providers.first?.id ?? ""
        }
        persist()
    }
}

