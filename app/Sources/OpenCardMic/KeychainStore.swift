import Foundation
import Security

enum KeychainStore {
    static let service = "opencardmic"

    private static func baseQuery(_ account: String) -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func read(account: String) -> String? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Updates the existing item in place and adds only when none exists, so a failed write never
    /// destroys the previous working credential. Returns the Security status.
    @discardableResult
    static func write(_ value: String, account: String) -> OSStatus {
        let data = Data(value.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(baseQuery(account) as CFDictionary, update as CFDictionary)
        if status != errSecItemNotFound { return status }
        var attrs = baseQuery(account)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        attrs[kSecValueData as String] = data
        return SecItemAdd(attrs as CFDictionary, nil)
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// The Keychain as a `SecretStore`.
struct KeychainSecrets: SecretStore {
    func read(account: String) -> String? { return KeychainStore.read(account: account) }
    func write(_ value: String, account: String) -> Bool { return KeychainStore.write(value, account: account) == errSecSuccess }
    func delete(account: String) { KeychainStore.delete(account: account) }
}

/// A device's 32-byte access key, stored like the server token (same Keychain service, same AfterFirstUnlock
/// protection), one item per serial so pairing one device never overwrites another's key. Never logged.
struct KeychainCardKeyStore: CardKeyStore {
    var serial: String
    var secrets: SecretStore = KeychainSecrets()

    private var account: String { return LockKeyAccount.account(serial: serial) }

    func loadKey() -> [UInt8]? {
        guard let hex = secrets.read(account: account), hex.count == CardLock.keyLength * 2 else { return nil }
        var out = [UInt8]()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        return out
    }

    func saveKey(_ key: [UInt8]) -> Bool {
        let hex = key.map { String(format: "%02x", Int($0)) }.joined()
        return secrets.write(hex, account: account)
    }

    func deleteKey() { secrets.delete(account: account) }
}
