import Foundation
import Security

/// Stores provider credentials outside UserDefaults while keeping one stable
/// Keychain service for every Quick Chat provider.
final class QuickChatKeyStore {
    static let shared = QuickChatKeyStore()

    private let service = "bartoszbak.org.Super.quick-chat"

    func apiKey(for provider: QuickChatProvider) -> String {
        apiKey(account: provider.rawValue)
    }

    func apiKey(for provider: QuickChatSearchProvider) -> String {
        apiKey(account: "search.\(provider.rawValue)")
    }

    private func apiKey(account: String) -> String {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return ""
        }
        guard status == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else {
            SuperLog.error("could not read Quick Chat API key; account=\(account); status=\(status)")
            return ""
        }
        return key
    }

    func setAPIKey(_ key: String, for provider: QuickChatProvider) {
        setAPIKey(key, account: provider.rawValue)
    }

    func setAPIKey(_ key: String, for provider: QuickChatSearchProvider) {
        setAPIKey(key, account: "search.\(provider.rawValue)")
    }

    private func setAPIKey(_ key: String, account: String) {
        let query = baseQuery(account: account)
        guard !key.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                SuperLog.error("could not delete Quick Chat API key; account=\(account); status=\(status)")
            }
            return
        }

        let data = Data(key.utf8)
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            SuperLog.error("could not update Quick Chat API key; account=\(account); status=\(updateStatus)")
            return
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus != errSecSuccess {
            SuperLog.error("could not save Quick Chat API key; account=\(account); status=\(addStatus)")
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
