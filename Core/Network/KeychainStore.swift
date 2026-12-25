import Foundation
import Security

/// 网关与签名配置（支持在「设置」页随时修改或导入，应对服务端轮换）
struct GatewayConfig: Codable, Equatable {
    var appId: String
    var appSecret: String
    var h5AppId: String
    var h5AppSecret: String
    var basicAuth: String
    /// 可选：若开启 AES 密文开关锁模式（32 位十六进制密钥）
    var vehicleAesKey: String
    var useEncryptedUnlock: Bool

    static let standard = GatewayConfig(
        appId: "S7qPWPU1",
        appSecret: "c5e0da7f4da28df805694ec3dd1fc6792e9df99d",
        h5AppId: "AiTXmBrm",
        h5AppSecret: "70c2c7458ab88ca9504ad0521f170075bc91f2f7",
        basicAuth: "bWNrOjEyMzQ1Ng==",
        vehicleAesKey: "ce2cd7cb57124c1349dd8543bf6fd31d",
        useEncryptedUnlock: true
    )
}

/// Keychain 安全存储（附带 App Group / UserDefaults 兜底，兼容重签与扩展读取）
final class KeychainStore {
    static let shared = KeychainStore()

    enum Key: String {
        case accessToken = "zeeholite.token"
        case userId = "zeeholite.userId"
        case phone = "zeeholite.phone"
        case gatewayConfig = "zeeholite.gatewayConfig"
    }

    private let service = "com.zeeholite.app.credentials"

    private init() {}

    func string(for key: Key) -> String? {
        if let data = readKeychain(account: key.rawValue),
           let text = String(data: data, encoding: .utf8),
           !text.isEmpty {
            return text
        }
        return UserDefaults.standard.string(forKey: key.rawValue)
    }

    func set(_ value: String?, for key: Key) {
        if let value, !value.isEmpty {
            writeKeychain(Data(value.utf8), account: key.rawValue)
            UserDefaults.standard.set(value, forKey: key.rawValue)
        } else {
            deleteKeychain(account: key.rawValue)
            UserDefaults.standard.removeObject(forKey: key.rawValue)
        }
    }

    func loadGatewayConfig() -> GatewayConfig {
        if let raw = string(for: .gatewayConfig),
           let data = raw.data(using: .utf8),
           var decoded = try? JSONDecoder().decode(GatewayConfig.self, from: data) {
            // 兼容旧版升级：若未手动填写 AES 密钥则自动补全默认官方控车密钥并启用密文通道
            if decoded.vehicleAesKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                decoded.vehicleAesKey = GatewayConfig.standard.vehicleAesKey
                decoded.useEncryptedUnlock = true
            }
            return decoded
        }
        return .standard
    }

    func saveGatewayConfig(_ config: GatewayConfig) {
        guard let data = try? JSONEncoder().encode(config),
              let raw = String(data: data, encoding: .utf8) else { return }
        set(raw, for: .gatewayConfig)
    }

    // MARK: - Keychain 底层读写

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private func readKeychain(account: String) -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func writeKeychain(_ data: Data, account: String) {
        let query = baseQuery(account: account)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    private func deleteKeychain(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}
