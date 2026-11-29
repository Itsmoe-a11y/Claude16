import Foundation
import Security

enum KeychainStore {
    private static let service = "dev.moe.claude16"
    private static let apiKeyAccount = "anthropic_api_key"
    private static let apiKeyFallback = "fallback_api_key"

    private static let sessionKeyAccount = "claude_web_session_key"
    private static let sessionKeyFallback = "fallback_claude_session_key"

    private static let cookieHeaderAccount = "claude_web_cookie_header"
    private static let cookieHeaderFallback = "fallback_claude_cookie_header"

    private static let orgUUIDAccount = "claude_web_org_uuid"
    private static let orgUUIDFallback = "fallback_claude_org_uuid"

    private static let accountEmailAccount = "claude_web_email"
    private static let accountEmailFallback = "fallback_claude_email"

    static func loadAPIKey() -> String {
        loadString(account: apiKeyAccount, fallbackKey: apiKeyFallback)
    }

    static func saveAPIKey(_ key: String) {
        saveString(key, account: apiKeyAccount, fallbackKey: apiKeyFallback)
    }

    static func deleteAPIKey() {
        deleteString(account: apiKeyAccount, fallbackKey: apiKeyFallback)
    }

    static func loadSessionKey() -> String {
        loadString(account: sessionKeyAccount, fallbackKey: sessionKeyFallback)
    }

    static func saveSessionKey(_ key: String) {
        saveString(key, account: sessionKeyAccount, fallbackKey: sessionKeyFallback)
    }

    static func deleteSessionKey() {
        deleteString(account: sessionKeyAccount, fallbackKey: sessionKeyFallback)
    }

    static func loadCookieHeader() -> String {
        loadString(account: cookieHeaderAccount, fallbackKey: cookieHeaderFallback)
    }

    static func saveCookieHeader(_ header: String) {
        saveString(header, account: cookieHeaderAccount, fallbackKey: cookieHeaderFallback)
    }

    static func deleteCookieHeader() {
        deleteString(account: cookieHeaderAccount, fallbackKey: cookieHeaderFallback)
    }

    static func loadOrganizationUUID() -> String {
        loadString(account: orgUUIDAccount, fallbackKey: orgUUIDFallback)
    }

    static func saveOrganizationUUID(_ uuid: String) {
        saveString(uuid, account: orgUUIDAccount, fallbackKey: orgUUIDFallback)
    }

    static func loadAccountEmail() -> String {
        loadString(account: accountEmailAccount, fallbackKey: accountEmailFallback)
    }

    static func saveAccountEmail(_ email: String) {
        saveString(email, account: accountEmailAccount, fallbackKey: accountEmailFallback)
    }

    static func clearClaudeAccountSession() {
        deleteSessionKey()
        deleteCookieHeader()
        deleteString(account: orgUUIDAccount, fallbackKey: orgUUIDFallback)
        deleteString(account: accountEmailAccount, fallbackKey: accountEmailFallback)
    }

    private static func loadString(account: String, fallbackKey: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return UserDefaults.standard.string(forKey: fallbackKey) ?? ""
        }
        return str
    }

    private static func saveString(_ value: String, account: String, fallbackKey: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            deleteString(account: account, fallbackKey: fallbackKey)
            return
        }
        guard let data = trimmed.data(using: .utf8) else { return }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                UserDefaults.standard.set(trimmed, forKey: fallbackKey)
            } else {
                UserDefaults.standard.removeObject(forKey: fallbackKey)
            }
        } else if status != errSecSuccess {
            UserDefaults.standard.set(trimmed, forKey: fallbackKey)
        } else {
            UserDefaults.standard.removeObject(forKey: fallbackKey)
        }
    }

    private static func deleteString(account: String, fallbackKey: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackKey)
    }
}
