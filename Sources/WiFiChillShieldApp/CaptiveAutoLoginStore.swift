import Foundation
import WiFiChillShieldCore

/// Manages user preferences (UserDefaults) and encrypted passwords (macOS Keychain)
/// for AIS WiFi and True WiFi captive portal auto-sign-in.
@MainActor
final class CaptiveAutoLoginStore: ObservableObject {
    @Published private(set) var settings: [CaptiveProvider: CaptiveProviderSettings] = [:]
    @Published private(set) var hasSavedPassword: [CaptiveProvider: Bool] = [:]

    private let defaultsKeyPrefix = "com.wifichillshield.captive."
    private let userDefaults: UserDefaults
    private let passwordStore: any PasswordStoring

    init(
        userDefaults: UserDefaults = .standard,
        passwordStore: any PasswordStoring = KeychainPasswordStore()
    ) {
        self.userDefaults = userDefaults
        self.passwordStore = passwordStore
        reload()
    }

    func reload() {
        var loadedSettings: [CaptiveProvider: CaptiveProviderSettings] = [:]
        var loadedPasswordFlags: [CaptiveProvider: Bool] = [:]

        for provider in CaptiveProvider.allCases {
            let enabled = userDefaults.bool(forKey: enabledKey(for: provider))
            let username = userDefaults.string(forKey: usernameKey(for: provider)) ?? ""
            loadedSettings[provider] = CaptiveProviderSettings(
                provider: provider,
                isEnabled: enabled,
                username: username
            )
            let pwd = passwordStore.loadPassword(for: provider) ?? ""
            loadedPasswordFlags[provider] = !pwd.isEmpty
        }

        self.settings = loadedSettings
        self.hasSavedPassword = loadedPasswordFlags
    }

    var hasAnyConfiguredEnabledProvider: Bool {
        CaptiveProvider.allCases.contains { credentials(for: $0) != nil }
    }

    var enabledProviderNames: [String] {
        CaptiveProvider.allCases.compactMap { provider in
            credentials(for: provider) != nil ? provider.displayName : nil
        }
    }

    func setting(for provider: CaptiveProvider) -> CaptiveProviderSettings {
        settings[provider] ?? CaptiveProviderSettings(provider: provider)
    }

    func password(for provider: CaptiveProvider) -> String {
        passwordStore.loadPassword(for: provider) ?? ""
    }

    /// Returns `(username, password)` if the provider is enabled and has non-empty credentials.
    func credentials(for provider: CaptiveProvider) -> (username: String, password: String)? {
        let cfg = setting(for: provider)
        let trimmedUser = cfg.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cfg.isEnabled, !trimmedUser.isEmpty else { return nil }
        guard let pwd = passwordStore.loadPassword(for: provider), !pwd.isEmpty else { return nil }
        return (trimmedUser, pwd)
    }

    func save(
        provider: CaptiveProvider,
        isEnabled: Bool,
        username: String,
        password: String
    ) throws {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        userDefaults.set(isEnabled, forKey: enabledKey(for: provider))
        userDefaults.set(trimmedUser, forKey: usernameKey(for: provider))
        try passwordStore.savePassword(password, for: provider)

        settings[provider] = CaptiveProviderSettings(
            provider: provider,
            isEnabled: isEnabled,
            username: trimmedUser
        )
        hasSavedPassword[provider] = !password.isEmpty
    }

    func clear(provider: CaptiveProvider) {
        userDefaults.set(false, forKey: enabledKey(for: provider))
        userDefaults.removeObject(forKey: usernameKey(for: provider))
        passwordStore.deletePassword(for: provider)

        settings[provider] = CaptiveProviderSettings(provider: provider, isEnabled: false, username: "")
        hasSavedPassword[provider] = false
    }

    private func enabledKey(for provider: CaptiveProvider) -> String {
        "\(defaultsKeyPrefix)\(provider.rawValue).enabled"
    }

    private func usernameKey(for provider: CaptiveProvider) -> String {
        "\(defaultsKeyPrefix)\(provider.rawValue).username"
    }
}
