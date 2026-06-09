import Foundation
import CryptoKit
import Security

/// Field-level encryption for free-text columns (titles, URLs, raw text).
/// One 256-bit key, generated on first use and stored in the login Keychain.
enum Crypto {
    private static let service = "com.sejas.locket.dbkey"
    private static let account = "primary"
    private static let hashSalt = "locket.title.v1"

    static let key: SymmetricKey = loadOrCreateKey()

    /// Encrypt a string → AES-GCM combined blob. nil/empty in → nil out.
    static func seal(_ string: String?) -> Data? {
        guard let string, !string.isEmpty else { return nil }
        return try? AES.GCM.seal(Data(string.utf8), using: key).combined
    }

    /// Decrypt a combined blob → string. nil/garbage in → nil out.
    static func open(_ blob: Data?) -> String? {
        guard let blob,
              let box = try? AES.GCM.SealedBox(combined: blob),
              let data = try? AES.GCM.open(box, using: key)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Stable salted hash, for grouping equal titles without decrypting.
    static func hash(_ string: String?) -> String? {
        guard let string, !string.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data((hashSalt + string).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Keychain

    private static func loadOrCreateKey() -> SymmetricKey {
        if let data = readKey() { return SymmetricKey(data: data) }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        writeKey(data)
        return key
    }

    private static func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func readKey() -> Data? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    private static func writeKey(_ data: Data) {
        var q = baseQuery()
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemDelete(q as CFDictionary)
        SecItemAdd(q as CFDictionary, nil)
    }
}
