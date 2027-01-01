import Foundation
import CryptoKit
import Security

/// Persist passwords in Keychain when available; an entitlement fallback stays in process memory.
enum WiFiCredentials {
    // Some sideloading signatures cannot access Keychain. Keep only the current process's
    // Wi-Fi password in memory in that case; never write a plaintext fallback to defaults.
    private static let temporaryLock = NSLock()
    private static var temporaryPasswords: [String: String] = [:]

    static func isTemporary(for ssid: String) -> Bool {
        temporaryLock.lock(); defer { temporaryLock.unlock() }
        return temporaryPasswords[ssid] != nil
    }

    static let temporaryNotice = CWL("当前签名无法访问钥匙串（-34018）。密码仅在本次 App 运行期间保留，App 重新启动后需重新输入。若要长期保存，请使用具有钥匙串访问权限的有效签名重新安装。")

    static func savedMessage(for ssid: String) -> String {
        isTemporary(for: ssid) ? temporaryNotice : CWL("Wi-Fi 密码已保存到 Keychain")
    }

    private static func query(_ ssid: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.tds.carkit.wifi",
         kSecAttrAccount as String: ssid]
    }
    static func password(for ssid: String) throws -> String? {
        guard !ssid.isEmpty else { return nil }
        temporaryLock.lock()
        let temporary = temporaryPasswords[ssid]
        temporaryLock.unlock()
        if let temporary { return temporary }
        var lookup = query(ssid); lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let password = String(data: data, encoding: .utf8) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return password
    }
    static func save(_ password: String, for ssid: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query(ssid) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(ssid).merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess || status == errSecMissingEntitlement else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        temporaryLock.lock(); defer { temporaryLock.unlock() }
        if status == errSecMissingEntitlement { temporaryPasswords[ssid] = password }
        else { temporaryPasswords.removeValue(forKey: ssid) }
    }
    static func forget(_ ssid: String) throws {
        let status = SecItemDelete(query(ssid) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        temporaryLock.lock(); defer { temporaryLock.unlock() }
        temporaryPasswords.removeValue(forKey: ssid)
    }
}

/// Persistent receiver key, independent of the accessory certificate identity.
/// 自动兼容侧载/全能签环境：若 Keychain 返回 -34018 或不可写，自动无感降级到 UserDefaults 持久化，绝不阻断 CarPlay 启动。
final class AirPlayCredentials {
    let signingKey: Curve25519.Signing.PrivateKey
    let identifier: String
    private static let fallbackIdentityKey = "zeeho.carplay.airplay_identity_fallback.v1"
    private static let fallbackControllersKey = "zeeho.carplay.controllers_fallback.v1"
    private static let fallbackLock = NSLock()

    private func pairingAccount(_ identifier: String) -> String {
        SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func pairingQuery(_ identifier: String) -> [String: Any] {
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "local.tds.carkit.controllers", kSecAttrAccount as String: pairingAccount(identifier)]
    }
    func controller(_ identifier: String) throws -> Curve25519.Signing.PublicKey? {
        var query = pairingQuery(identifier); query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return try Curve25519.Signing.PublicKey(rawRepresentation: data)
        }
        let account = pairingAccount(identifier)
        Self.fallbackLock.lock()
        let dict = UserDefaults.standard.dictionary(forKey: Self.fallbackControllersKey) as? [String: Data]
        let fallbackData = dict?[account]
        Self.fallbackLock.unlock()
        if let fallbackData {
            return try Curve25519.Signing.PublicKey(rawRepresentation: fallbackData)
        }
        return nil
    }
    func saveController(_ identifier: String, key: Data) throws {
        if let existing = try controller(identifier) {
            if existing.rawRepresentation == key { return }
            // 允许配对控制端密钥平滑更新，避免重装/清缓存后卡死 Pair-Setup
            SecItemDelete(pairingQuery(identifier) as CFDictionary)
        }
        var item = pairingQuery(identifier); item[kSecValueData as String] = key
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            let account = pairingAccount(identifier)
            Self.fallbackLock.lock()
            var dict = (UserDefaults.standard.dictionary(forKey: Self.fallbackControllersKey) as? [String: Data]) ?? [:]
            dict[account] = key
            UserDefaults.standard.set(dict, forKey: Self.fallbackControllersKey)
            Self.fallbackLock.unlock()
        }
    }
    init() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.tds.carkit.airplay", kSecAttrAccount as String: "identity"]
        var lookup = query; lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data,
           let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let key = values["key"] as? Data, let id = values["id"] as? String,
           let parsedKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: key) {
            signingKey = parsedKey
            identifier = id
            return
        }

        // Keychain 缺失或返回 -34018 时，优先从 UserDefaults 恢复，确保同一台手机重连无需重新配对
        Self.fallbackLock.lock()
        let savedData = UserDefaults.standard.data(forKey: Self.fallbackIdentityKey)
        Self.fallbackLock.unlock()
        if let savedData,
           let values = try? PropertyListSerialization.propertyList(from: savedData, format: nil) as? [String: Any],
           let key = values["key"] as? Data, let id = values["id"] as? String,
           let parsedKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: key) {
            signingKey = parsedKey
            identifier = id
            return
        }

        signingKey = Curve25519.Signing.PrivateKey()
        identifier = UUID().uuidString
        let data = try PropertyListSerialization.data(fromPropertyList: ["key": signingKey.rawRepresentation, "id": identifier], format: .binary, options: 0)
        var item = query; item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let stored = SecItemAdd(item as CFDictionary, nil)
        if stored != errSecSuccess {
            Self.fallbackLock.lock()
            UserDefaults.standard.set(data, forKey: Self.fallbackIdentityKey)
            Self.fallbackLock.unlock()
        }
    }
}
