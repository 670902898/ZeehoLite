import CommonCrypto
import CryptoKit
import Foundation

/// 极核 App 网关 & H5 网关签名工具与 AES 加解密工具
enum GatewaySigner {
    struct SignedHeaders {
        let sign: String
        let param: String
        let timestamp: String
        let nonce: String
        let appId: String
    }

    /// App 网关签名：md5(sha1(query + bodyJSON + param + appSecret))
    static func signApp(
        query: String = "",
        bodyJSON: String = "",
        config: GatewayConfig
    ) -> SignedHeaders {
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let nonce = timestamp + randomAlphanumeric(16)
        let param = "appId=\(config.appId)&nonce=\(nonce)&timestamp=\(timestamp)"
        let raw = query + bodyJSON + param + config.appSecret
        return SignedHeaders(
            sign: md5Hex(sha1Hex(raw)),
            param: param,
            timestamp: timestamp,
            nonce: nonce,
            appId: config.appId
        )
    }

    /// H5 网关签名（签到 / 盲盒）：md5(sha1(query + param + h5AppSecret))
    static func signH5(
        query: String = "",
        config: GatewayConfig
    ) -> SignedHeaders {
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let nonce = UUID().uuidString.lowercased()
        let param = "appId=\(config.h5AppId)&nonce=\(nonce)&timestamp=\(timestamp)"
        let raw = query + param + config.h5AppSecret
        return SignedHeaders(
            sign: md5Hex(sha1Hex(raw)),
            param: param,
            timestamp: timestamp,
            nonce: nonce,
            appId: config.h5AppId
        )
    }

    /// 每次请求动态生成官方格式随机 UA，避免固定设备指纹被风控标记 31001
    static func randomOfficialUA() -> String {
        let iosVersions = ["17.5.1", "17.6.1", "18.0.1", "18.1.1", "18.2"]
        let models: [(String, String)] = [
            ("iPhone15,2", "1179*2556"),
            ("iPhone15,3", "1290*2796"),
            ("iPhone16,1", "1179*2556"),
            ("iPhone16,2", "1290*2796"),
            ("iPhone17,1", "1206*2622")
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

    static func randomAlphanumeric(_ length: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count, using: &rng)] })
    }

    /// AES-256-ECB + PKCS7 加密（用于可选的密文版 4G 开关锁）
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
}
