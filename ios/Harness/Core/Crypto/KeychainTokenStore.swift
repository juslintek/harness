import Foundation
import Security

public final class KeychainTokenStore: Sendable {
    public static let shared = KeychainTokenStore()

    private let service: String

    public init(service: String = "dev.harness.mobile.keychain") {
        self.service = service
    }

    public func saveToken(_ token: String, for instanceId: String) throws {
        guard let data = token.data(using: .utf8) else { return }
        let account = "token_\(instanceId)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            try saveItem(data: data, account: account)
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    public func getToken(for instanceId: String) -> String? {
        guard let data = try? readItem(account: "token_\(instanceId)") else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func deleteToken(for instanceId: String) {
        deleteItem(account: "token_\(instanceId)")
    }

    public func saveKeyData(_ data: Data, tag: String) throws {
        try saveItem(data: data, account: "key_\(tag)")
    }

    public func getKeyData(tag: String) throws -> Data? {
        try readItem(account: "key_\(tag)")
    }

    public func deleteKeyData(tag: String) {
        deleteItem(account: "key_\(tag)")
    }

    public func clearAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func saveItem(data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private func readItem(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return try Self.readData(status: status, value: result)
    }

    static func readData(status: OSStatus, value: AnyObject?) throws -> Data? {
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        guard let data = value as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        return data
    }

    private func deleteItem(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
