import Foundation
import Security
import WiFiChillShieldCore

enum KeychainError: Error, LocalizedError {
    case unexpectedStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if let msg = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error: \(msg)"
            }
            return "Keychain error (status \(status))"
        }
    }
}

protocol PasswordStoring: Sendable {
    func savePassword(_ password: String, for provider: CaptiveProvider) throws
    func loadPassword(for provider: CaptiveProvider) -> String?
    func deletePassword(for provider: CaptiveProvider)
}

struct KeychainPasswordStore: PasswordStoring {
    let serviceName: String

    init(serviceName: String = KeychainStore.defaultServiceName) {
        self.serviceName = serviceName
    }

    func savePassword(_ password: String, for provider: CaptiveProvider) throws {
        try KeychainStore.savePassword(password, for: provider, serviceName: serviceName)
    }

    func loadPassword(for provider: CaptiveProvider) -> String? {
        KeychainStore.loadPassword(for: provider, serviceName: serviceName)
    }

    func deletePassword(for provider: CaptiveProvider) {
        KeychainStore.deletePassword(for: provider, serviceName: serviceName)
    }
}

/// Stores captive portal passwords securely in the user's macOS Login Keychain.
enum KeychainStore {
    static let defaultServiceName = "com.wifichillshield.app.captive-login"

    static func savePassword(
        _ password: String,
        for provider: CaptiveProvider,
        serviceName: String = defaultServiceName
    ) throws {
        if password.isEmpty {
            deletePassword(for: provider, serviceName: serviceName)
            return
        }

        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: provider.keychainAccount
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecAttrLabel as String: "WiFi Chill Shield — \(provider.displayName)"
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            addQuery[kSecAttrLabel as String] = "WiFi Chill Shield — \(provider.displayName)"

            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
            return
        }

        throw KeychainError.unexpectedStatus(updateStatus)
    }

    static func loadPassword(
        for provider: CaptiveProvider,
        serviceName: String = defaultServiceName
    ) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func deletePassword(
        for provider: CaptiveProvider,
        serviceName: String = defaultServiceName
    ) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: provider.keychainAccount
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}
