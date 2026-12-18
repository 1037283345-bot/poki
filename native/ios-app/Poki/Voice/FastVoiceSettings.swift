import Foundation

/// Persisted settings for Fast Voice mode and its optional Soniox API key.
/// The mode toggle is stored in UserDefaults under `voice.` (backed up by `SettingsVault`).
/// The Soniox API key is stored strictly in the Keychain and never written to UserDefaults or logs.
enum FastVoiceSettings {
    static let enabledKey = "voice.fast.enabled"
    static let sonioxKeyAccount = "voice.soniox.apiKey"

    static var isEnabled: Bool {
        get { isEnabled(in: .live) }
        set { setEnabled(newValue, in: .live) }
    }

    static func isEnabled(in storage: PokiStorage = .live) -> Bool {
        storage.defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, in storage: PokiStorage = .live) {
        storage.defaults.set(enabled, forKey: enabledKey)
        ModelKeys.saved += 1
        if storage.defaults === UserDefaults.standard {
            SettingsVault.save()
        }
    }

    static func apiKey(in storage: PokiStorage = .live) -> String? {
        guard let data = try? Keychain.read(sonioxKeyAccount, storage: storage),
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func hasAPIKey(in storage: PokiStorage = .live) -> Bool {
        apiKey(in: storage) != nil
    }

    static func saveAPIKey(_ key: String, in storage: PokiStorage = .live) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            removeAPIKey(in: storage)
            return
        }
        try Keychain.write(Data(trimmed.utf8), account: sonioxKeyAccount, storage: storage)
        ModelKeys.saved += 1
    }

    static func removeAPIKey(in storage: PokiStorage = .live) {
        Keychain.delete(sonioxKeyAccount, storage: storage)
        ModelKeys.saved += 1
    }
}
