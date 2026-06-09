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
    /// `key` is parameterized so selfcheck can use an ephemeral key without
    /// touching the Keychain (which would prompt for unsigned `swift run` binaries).
    static func seal(_ string: String?, key: SymmetricKey = Crypto.key) -> Data? {
        guard let string, !string.isEmpty else { return nil }
        return try? AES.GCM.seal(Data(string.utf8), using: key).combined
    }

    /// Decrypt a combined blob → string. nil/garbage in → nil out.
    static func open(_ blob: Data?, key: SymmetricKey = Crypto.key) -> String? {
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
        switch readKey() {
        case .found(let data):
            return SymmetricKey(data: data)
        case .notFound:
            // Genuinely absent — first launch. Create and persist.
            let key = SymmetricKey(size: .bits256)
            writeKey(key.withUnsafeBytes { Data($0) })
            return key
        case .error(let status):
            // Transient failure (e.g. keychain locked at login). DO NOT overwrite
            // the stored key — that would make all existing ciphertext permanently
            // undecryptable. Use a session-only key; its writes won't decrypt next
            // launch, but the historical data survives.
            Log.crypto.error("keychain read failed (\(status)); using session-only key")
            return SymmetricKey(size: .bits256)
        }
    }

    private enum KeyReadResult {
        case found(Data)
        case notFound
        case error(OSStatus)
    }

    private static func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func readKey() -> KeyReadResult {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data else { return .error(errSecDecode) }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        default:
            return .error(status)
        }
    }

    private static func writeKey(_ data: Data) {
        var q = baseQuery()
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemDelete(q as CFDictionary)
        SecItemAdd(q as CFDictionary, nil)
    }
}
