import CommonCrypto
import CryptoKit
import Foundation
import Security

/// 极核官方 App 网关 & H5 网关默认凭据配置（内置 AE3 Pro 官方网关参数，支持高级自定义覆盖）
struct GatewayConfig: Codable, Equatable {
    var appId: String = "S7qPWPU1"
    var appSecret: String = "c5e0da7f4da28df805694ec3dd1fc6792e9df99d"
    var h5AppId: String = "AiTXmBrm"
    var h5AppSecret: String = "70c2c7458ab88ca9504ad0521f170075bc91f2f7"
    var basicAuth: String = "bWNrOjEyMzQ1Ng=="
    var vehicleAesKey: String = "9dbc2cbf2ec327699301b495010316ec"
    var useEncryptedUnlock: Bool = true
}

/// 极核 App 网关 & H5 网关签名工具与 AES/HMAC 加解密工具
enum GatewaySigner {
    struct SignedHeaders {
        let sign: String
        let param: String
        let timestamp: String
        let nonce: String
        let appId: String
    }

    /// App 网关签名（100% 对齐原版 AppCredentials.kt）：md5(sha1(rawQuery + bodyJSON + param + appSecret))
    static func signApp(
        rawQuery: String = "",
        bodyJSON: String = "",
        config: GatewayConfig
    ) -> SignedHeaders {
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let nonce = timestamp + randomAlphanumeric(16)
        let param = "appId=\(config.appId)&nonce=\(nonce)&timestamp=\(timestamp)"
        let raw = rawQuery + bodyJSON + param + config.appSecret
        return SignedHeaders(
            sign: md5Hex(sha1Hex(raw)),
            param: param,
            timestamp: timestamp,
            nonce: nonce,
            appId: config.appId
        )
    }

    /// H5 网关签名（100% 对齐原版 AppCredentials.kt：signin 类走 h5AppId/h5Secret 并纳入 body；普通 H5 如胎压统计走 appId/appSecret 且不纳入 body）
    static func signH5(
        rawQuery: String = "",
        bodyJSON: String = "",
        isSignIn: Bool = true,
        config: GatewayConfig
    ) -> SignedHeaders {
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let nonce = UUID().uuidString.lowercased()
        let appId = isSignIn ? config.h5AppId : config.appId
        let secret = isSignIn ? config.h5AppSecret : config.appSecret
        let param = "appId=\(appId)&nonce=\(nonce)&timestamp=\(timestamp)"
        let raw = rawQuery + (isSignIn ? bodyJSON : "") + param + secret
        return SignedHeaders(
            sign: md5Hex(sha1Hex(raw)),
            param: param,
            timestamp: timestamp,
            nonce: nonce,
            appId: appId
        )
    }

    /// 动态生成官方格式 UA，避免固定设备指纹触发网关 31001 风控
    static func randomOfficialUA() -> String {
        let iosVersions = ["18.1.1", "18.2", "18.3.1", "26.0", "26.2"]
        let models: [(String, String)] = [
            ("iPhone16,1", "1179*2556"),
            ("iPhone16,2", "1290*2796"),
            ("iPhone17,1", "1206*2622"),
            ("iPhone17,2", "1320*2868"),
        ]
        var rng = SystemRandomNumberGenerator()
        let ios = iosVersions[Int.random(in: 0..<iosVersions.count, using: &rng)]
        let model = models[Int.random(in: 0..<models.count, using: &rng)]
        let net = Bool.random(using: &rng) ? "WWAN" : "WIFI"
        let deviceUUID = UUID().uuidString.uppercased()
        return "MOBILE|iOS|\(ios)|ZEEHO_APP|3.0.1|iPhone|\(model.0)|\(model.1)|\(deviceUUID)|\(net)|iOS"
    }

    static func sha1Hex(_ text: String) -> String {
        Insecure.SHA1.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func randomAlphanumeric(_ length: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count, using: &rng)] })
    }

    /// AES-128/192/256-ECB + PKCS7 加密（用于密文版 4G 开关锁）
    static func aesECBEncryptBase64(plainText: String, keyASCII: String) -> String? {
        let keyData = Data(keyASCII.utf8)
        let plainData = Data(plainText.utf8)
        guard [16, 24, 32].contains(keyData.count) else { return nil }
        var out = Data(count: plainData.count + kCCBlockSizeAES128)
        let outCap = out.count
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            plainData.withUnsafeBytes { inPtr in
                keyData.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, keyData.count,
                        nil,
                        inPtr.baseAddress, plainData.count,
                        outPtr.baseAddress, outCap,
                        &outLen
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLen
        return out.base64EncodedString()
    }

    /// AES-128/192/256-ECB + PKCS7 解密（用于 AE3 Pro 0x5B 蓝牙挑战解密）
    static func aesECBDecrypt(cipherData: Data, keyData: Data) -> Data? {
        guard !cipherData.isEmpty, cipherData.count % kCCBlockSizeAES128 == 0,
              [16, 24, 32].contains(keyData.count) else { return nil }
        var out = Data(count: cipherData.count + kCCBlockSizeAES128)
        let outCap = out.count
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            cipherData.withUnsafeBytes { inPtr in
                keyData.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, keyData.count,
                        nil,
                        inPtr.baseAddress, cipherData.count,
                        outPtr.baseAddress, outCap,
                        &outLen
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLen
        return out
    }

    /// AES-256-CBC + PKCS7 解密（用于从旧版 KMP KeychainAppStore 无感迁移已登录账号）
    static func aesCBCDecrypt(cipherData: Data, keyData: Data, ivData: Data) -> Data? {
        guard !cipherData.isEmpty, cipherData.count % kCCBlockSizeAES128 == 0,
              keyData.count == 32, ivData.count == 16 else { return nil }
        var out = Data(count: cipherData.count + kCCBlockSizeAES128)
        let outCap = out.count
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            cipherData.withUnsafeBytes { inPtr in
                keyData.withUnsafeBytes { keyPtr in
                    ivData.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, keyData.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, cipherData.count,
                            outPtr.baseAddress, outCap,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess, outLen > 0 else { return nil }
        out.count = outLen
        return out
    }
}

/// 本地多账号实体（保留原 KMP id / userid 结构，确保旧版充放电台账 scopeKey 100% 无缝衔接）
struct NativeAccount: Codable, Identifiable, Equatable {
    var id: String
    var token: String
    var userId: String
    var name: String
    var phone: String?

    var displayTitle: String {
        if !name.isEmpty { return name }
        if let p = phone, p.count >= 7 { return "\(p.prefix(3))****\(p.suffix(4))" }
        if !userId.isEmpty { return "UID \(userId.suffix(6))" }
        return "极核账号"
    }
}

struct NativeAccountSnapshot: Codable, Equatable {
    var accounts: [NativeAccount] = []
    var activeAccountId: String = ""
    var selectedVin: String = ""
    var selectedVehicleOwnerId: String = ""
    var gatewayConfig: GatewayConfig = GatewayConfig()
}

/// 旧版 KMP KeychainAppStore (io.github.lswlc33.zeehocoui.snapshot.v1 + coui-secure-snapshots-v1/*.bin) 无感迁移读取器
enum LegacyCouiSnapshotMigrator {
    private static let manifestMagic = Data([0x5A, 0x43, 0x53, 0x01])
    private static let fileMagic = Data([0x5A, 0x43, 0x46, 0x01])

    struct MigratedTelemetryPoint {
        let vin: String
        let timeMs: Int64
        let soc: Double?
        let voltage: Double?
        let tempC: Double?
    }

    struct MigratedResult {
        let snapshot: NativeAccountSnapshot
        let historyPoints: [MigratedTelemetryPoint]
    }

    static func tryMigrate() -> MigratedResult? {
        guard let manifest = readLegacyManifest(),
              let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let genHex = manifest.generation.map { String(format: "%02x", $0) }.joined()
        let blobURL = appSupport
            .appendingPathComponent("coui-secure-snapshots-v1", isDirectory: true)
            .appendingPathComponent("\(genHex).bin", isDirectory: false)
        guard let blob = try? Data(contentsOf: blobURL),
              blob.count >= 68,
              blob.prefix(4) == fileMagic,
              (blob.count - 4 - 16 - 32) % 16 == 0 else {
            return nil
        }
        let authenticated = blob.prefix(blob.count - 32)
        let tag = blob.suffix(32)
        let expectedTag = Data(HMAC<SHA256>.authenticationCode(for: authenticated, using: SymmetricKey(data: manifest.hmacKey)))
        guard expectedTag == tag else { return nil }

        let iv = blob.subdata(in: 4..<20)
        let cipher = blob.subdata(in: 20..<(blob.count - 32))
        guard let plain = GatewaySigner.aesCBCDecrypt(cipherData: cipher, keyData: manifest.aesKey, ivData: iv),
              let root = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              let rows = root["accounts"] as? [[String: Any]] else {
            return nil
        }

        var accounts: [NativeAccount] = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty,
                  let token = row["token"] as? String, !token.isEmpty else { continue }
            let uid = (row["userid"] as? String) ?? ""
            let name = (row["confirmedName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackName = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolvedName: String = {
                if let n = name, !n.isEmpty { return n }
                return fallbackName
            }()
            accounts.append(NativeAccount(
                id: id,
                token: token,
                userId: uid,
                name: resolvedName,
                phone: nil
            ))
        }
        guard !accounts.isEmpty else { return nil }

        let active = (root["active"] as? String) ?? accounts[0].id
        let selectedVin = (root["selectedVin"] as? String) ?? ""
        let selectedOwner = (root["selectedVehicleAccountId"] as? String) ?? active

        var points: [MigratedTelemetryPoint] = []
        if let hist = root["history"] as? [[String: Any]] {
            for h in hist {
                guard let vin = h["vin"] as? String, !vin.isEmpty,
                      let t = (h["t"] as? NSNumber)?.int64Value, t > 0 else { continue }
                let soc = (h["soc"] as? NSNumber)?.doubleValue
                let v = (h["v"] as? NSNumber)?.doubleValue
                let c = (h["c"] as? NSNumber)?.doubleValue
                points.append(MigratedTelemetryPoint(vin: vin, timeMs: t, soc: soc, voltage: v, tempC: c))
            }
        }

        let snap = NativeAccountSnapshot(
            accounts: accounts,
            activeAccountId: accounts.contains(where: { $0.id == active }) ? active : accounts[0].id,
            selectedVin: selectedVin,
            selectedVehicleOwnerId: selectedOwner,
            gatewayConfig: GatewayConfig()
        )
        DiagnosticsStore.log("MIGRATE", "已从旧版安全快照无感恢复 \(accounts.count) 个已登录账号（VIN=\(selectedVin.suffix(6))）", level: .ok)
        return MigratedResult(snapshot: snap, historyPoints: points)
    }

    private struct Manifest {
        let generation: Data
        let aesKey: Data
        let hmacKey: Data
    }

    private static func readLegacyManifest() -> Manifest? {
        var queries: [[String: Any]] = [
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "io.github.lswlc33.zeehocoui.snapshot.v1",
                kSecAttrAccount as String: "active-generation",
                kSecAttrSynchronizable as String: false,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
        ]
        for infoKey in ["ZeehoLegacyPrivateKeychainAccessGroup", "ZeehoWidgetKeychainAccessGroup"] {
            if let group = Bundle.main.object(forInfoDictionaryKey: infoKey) as? String,
               !group.isEmpty, !group.contains("$(") {
                var q = queries[0]
                q[kSecAttrAccessGroup as String] = group
                queries.append(q)
            }
        }
        for q in queries {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &item)
            if status == errSecSuccess,
               let data = item as? Data,
               data.count == 84,
               data.prefix(4) == manifestMagic {
                return Manifest(
                    generation: data.subdata(in: 4..<20),
                    aesKey: data.subdata(in: 20..<52),
                    hmacKey: data.subdata(in: 52..<84)
                )
            }
        }
        return nil
    }
}

/// 纯 Swift Keychain 账号存储（使用应用隐式默认 Keychain 组，兼容全能签重签，不触发 -34018）
final class NativeAccountStore {
    static let shared = NativeAccountStore()

    private let service = "io.github.lswlc33.zeehocoui.native.accounts.v1"
    private let accountKey = "snapshot"
    private let lock = NSLock()

    private init() {}

    func loadOrMigrate() -> (snapshot: NativeAccountSnapshot, migratedPoints: [LegacyCouiSnapshotMigrator.MigratedTelemetryPoint]) {
        lock.lock()
        defer { lock.unlock() }

        if let existing = readUnlocked() {
            return (existing, [])
        }
        if let migrated = LegacyCouiSnapshotMigrator.tryMigrate() {
            saveUnlocked(migrated.snapshot)
            return (migrated.snapshot, migrated.historyPoints)
        }
        return (NativeAccountSnapshot(), [])
    }

    func save(_ snapshot: NativeAccountSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        saveUnlocked(snapshot)
    }

    private func readUnlocked() -> NativeAccountSnapshot? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let decoded = try? JSONDecoder().decode(NativeAccountSnapshot.self, from: data) else {
            return nil
        }
        return decoded
    }

    private func saveUnlocked(_ snapshot: NativeAccountSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey,
            kSecAttrSynchronizable as String: false,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            for (k, v) in attrs { addQuery[k] = v }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}
