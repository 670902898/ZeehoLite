import CoreFoundation
import Darwin
import Foundation
import Network
import Security

/// 极核 6.2 寸仪表 PXC/MotoPlay 投屏共享协议层（同时编译进主 App 与 Broadcast 扩展）
enum CastError: Error, LocalizedError {
    case reason(String)

    var errorDescription: String? {
        switch self {
        case .reason(let msg): return msg
        }
    }
}

struct CastPorts: Codable, Equatable {
    var control: UInt16 = 10922
    var auxiliary: UInt16 = 10711
    var video: UInt16 = 10710
    var announcement: UInt16 = 10930

    static let standardIOS = CastPorts()
    var listenerPorts: [UInt16] { [control, auxiliary, video] }
}

struct CastVideoProfile: Codable, Equatable {
    var width: Int = 1024
    var height: Int = 600
    var fps: Int = 30
    var bitrate: Int = 2_500_000

    static let standard = CastVideoProfile(width: 1024, height: 600, fps: 30, bitrate: 2_500_000)
    static let smooth = CastVideoProfile(width: 1024, height: 600, fps: 24, bitrate: 1_800_000)
    static let compat = CastVideoProfile(width: 800, height: 480, fps: 20, bitrate: 1_200_000)
}

/// 绑定的车机 Wi-Fi 路由证据（确保投屏流量仅经由车机 Wi-Fi 网卡，绝不绕走蜂窝网络）
struct CastWiFiRoute: Codable, Equatable {
    let interfaceName: String
    let interfaceIndex: Int
    let sourceIP: String
    let targetIP: String

    func parameters(interface: NWInterface, localPort: NWEndpoint.Port = .any) throws -> NWParameters {
        guard let ipv4 = IPv4Address(sourceIP) else {
            throw CastError.reason("本机 Wi-Fi IP 无效")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredInterfaceType = .wifi
        params.requiredInterface = interface
        params.prohibitedInterfaceTypes = [.cellular, .wiredEthernet, .loopback, .other]
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(ipv4), port: localPort)
        params.includePeerToPeer = false
        params.allowLocalEndpointReuse = true
        return params
    }
}

enum CastRouteChecks {
    /// 获取指定 Wi-Fi 网卡上与目标 IP 同网段的本机 IPv4 地址
    static func sourceIP(interfaceName: String, targetIP: String) -> String? {
        var targetAddr = in_addr()
        guard inet_pton(AF_INET, targetIP, &targetAddr) == 1 else { return nil }
        let targetBits = UInt32(bigEndian: targetAddr.s_addr)

        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }

        var ptr = list
        while let node = ptr {
            let item = node.pointee
            ptr = item.ifa_next
            guard String(cString: item.ifa_name) == interfaceName,
                  (item.ifa_flags & UInt32(IFF_UP)) != 0,
                  (item.ifa_flags & UInt32(IFF_LOOPBACK)) == 0,
                  let addrPtr = item.ifa_addr,
                  let maskPtr = item.ifa_netmask,
                  Int32(addrPtr.pointee.sa_family) == AF_INET,
                  Int32(maskPtr.pointee.sa_family) == AF_INET else { continue }

            let addr = UnsafeRawPointer(addrPtr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            let maskAddr = UnsafeRawPointer(maskPtr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            let bits = UInt32(bigEndian: addr.s_addr)
            let mask = UInt32(bigEndian: maskAddr.s_addr)
            guard bits != targetBits, (bits & mask) == (targetBits & mask) else { continue }

            var copy = addr
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &copy, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                return String(cString: buf)
            }
        }
        return nil
    }

    static func captureRoute(path: Network.NWPath, targetIP: String) throws -> CastWiFiRoute {
        guard path.status == .satisfied, path.usesInterfaceType(.wifi) else {
            throw CastError.reason("未检测到可用 Wi-Fi 通道，请先连接车机热点（如 ZEEHO-xxxx）")
        }
        guard let wifi = path.availableInterfaces.first(where: { $0.type == .wifi }) else {
            throw CastError.reason("未找到 Wi-Fi 网卡接口")
        }
        guard let ip = sourceIP(interfaceName: wifi.name, targetIP: targetIP) else {
            throw CastError.reason("当前 Wi-Fi 网段与仪表 IP（\(targetIP)）不一致，请确认已连上车机热点")
        }
        return CastWiFiRoute(
            interfaceName: wifi.name,
            interfaceIndex: wifi.index,
            sourceIP: ip,
            targetIP: targetIP
        )
    }
}

/// 跨进程（主 App ↔ Broadcast 扩展）投屏授权票据
struct CastGrant: Codable, Equatable {
    let id: String
    let targetIP: String
    let route: CastWiFiRoute
    let ports: CastPorts
    let profile: CastVideoProfile
    let issuedAt: TimeInterval
    let expiresAt: TimeInterval
    var revoked: Bool
    var reason: String
}

/// 跨进程投屏实时心跳状态
struct CastHeartbeat: Codable, Equatable {
    let grantId: String
    let updatedAt: TimeInterval
    let phase: String
    let detail: String
    let isActive: Bool
    let probeAccepted: Bool
    let connectedPorts: [UInt16]
    let sentFrames: UInt64
    let sentBytes: UInt64
    let droppedFrames: UInt64
    let width: Int
    let height: Int
    let fps: Int

    var isFresh: Bool {
        abs(Date().timeIntervalSince1970 - updatedAt) < 5
    }
}

/// 投屏跨进程邮箱（自动兼容重签后的 App Group 组名）
final class CastMailbox {
    static let changedNotification = "com.zeeholite.app.cast-grant-changed"

    private let directory: URL

    static func resolvedGroupID(bundle: Bundle = .main) -> String {
        let probe: (String) -> URL? = { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        var candidates: [String] = []
        let info = bundle.infoDictionary ?? [:]
        if let explicit = info["ZeehoLiteAppGroupID"] as? String { candidates.append(explicit) }
        if let list = info["ALTAppGroups"] as? [String] { candidates.append(contentsOf: list) }
        if let single = info["ALTAppGroups"] as? String { candidates.append(single) }

        // 尝试从自身或宿主 embedded.mobileprovision 提取重签后的应用组
        let profileURLs: [URL] = [
            bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
            bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }

        for url in profileURLs {
            if let data = try? Data(contentsOf: url),
               let s = data.range(of: Data("<?xml".utf8)),
               let e = data.range(of: Data("</plist>".utf8), in: s.lowerBound..<data.endIndex),
               let plist = try? PropertyListSerialization.propertyList(
                from: data.subdata(in: s.lowerBound..<e.upperBound), options: [], format: nil
               ) as? [String: Any],
               let ent = plist["Entitlements"] as? [String: Any],
               let groups = ent["com.apple.security.application-groups"] as? [String] {
                candidates.append(contentsOf: groups)
            }
        }
        candidates.append("group.com.zeeholite.app")

        for group in candidates where group.hasPrefix("group.") {
            if probe(group) != nil { return group }
        }
        return candidates.first ?? "group.com.zeeholite.app"
    }

    init() throws {
        let groupID = Self.resolvedGroupID()
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            throw CastError.reason("App Group 共享容器不可用（\(groupID)），请确认重签时保留了 App Group 权限")
        }
        directory = root.appendingPathComponent("Cast", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func writeGrant(_ grant: CastGrant) throws {
        let data = try JSONEncoder().encode(grant)
        try data.write(to: directory.appendingPathComponent("grant.json"), options: [.atomic])
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(Self.changedNotification as CFString),
            nil, nil, true
        )
    }

    func readGrant() throws -> CastGrant {
        let data = try Data(contentsOf: directory.appendingPathComponent("grant.json"))
        return try JSONDecoder().decode(CastGrant.self, from: data)
    }

    func revokeGrant(id: String, reason: String) {
        guard var grant = try? readGrant(), grant.id == id, !grant.revoked else { return }
        grant.revoked = true
        grant.reason = reason
        try? writeGrant(grant)
    }

    func writeHeartbeat(_ hb: CastHeartbeat) {
        guard let data = try? JSONEncoder().encode(hb) else { return }
        try? data.write(to: directory.appendingPathComponent("heartbeat.json"), options: [.atomic])
    }

    func readHeartbeat() -> CastHeartbeat? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("heartbeat.json")) else { return nil }
        return try? JSONDecoder().decode(CastHeartbeat.self, from: data)
    }
}

/// 随机会话 RSA-2048 身份（用于 PXC 0x10010 对仪表 HUID 做原始 PKCS#1 v1.5 签名）
final class CastRSAIdentity {
    private let privateKey: SecKey
    private let publicSPKIDER: Data
    let phoneUUID = UUID().uuidString

    var publicKeyBase64: String { publicSPKIDER.base64EncodedString() }

    init() throws {
        var error: Unmanaged<CFError>?
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false]
        ]
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error),
              let pub = SecKeyCopyPublicKey(key),
              let rawPub = SecKeyCopyExternalRepresentation(pub, &error) as Data? else {
            throw CastError.reason("RSA2048 密钥生成失败")
        }
        self.privateKey = key
        // Security 导出的是 PKCS#1，仪表要求 X.509 SubjectPublicKeyInfo
        let algID = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
        self.publicSPKIDER = Self.derWrap(0x30, algID + Self.derWrap(0x03, Data([0x00]) + rawPub))
    }

    func signHUID(_ huid: String) throws -> Data {
        let msg = Data(huid.utf8)
        guard !msg.isEmpty, msg.count <= SecKeyGetBlockSize(privateKey) - 11 else {
            throw CastError.reason("HUID 长度异常")
        }
        var error: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(privateKey, .rsaSignatureDigestPKCS1v15Raw, msg as CFData, &error) else {
            throw CastError.reason("HUID 签名失败")
        }
        return sig as Data
    }

    private static func derWrap(_ tag: UInt8, _ body: Data) -> Data {
        var out = Data([tag])
        if body.count < 128 {
            out.append(UInt8(body.count))
        } else if body.count < 256 {
            out.append(contentsOf: [0x81, UInt8(body.count)])
        } else {
            out.append(contentsOf: [0x82, UInt8(body.count >> 8), UInt8(body.count & 0xFF)])
        }
        out.append(body)
        return out
    }
}

/// PXC 线缆协议帧打包与解包工具
enum CastWire {
    static let startCode = Data([0, 0, 0, 1])
    static let audNAL = Data([0, 0, 0, 1, 9, 0x10])
    static let maxControlBytes = 131_072
    static let maxFrameBytes = 2 * 1024 * 1024

    struct ControlFrame {
        let command: UInt32
        let identifier: UInt32
        let payload: Data
    }

    struct AuxFrame {
        let command: UInt16
        let token: UInt32
        let payload: Data
    }

    static func u16(_ d: Data, _ offset: Int) -> UInt16 {
        UInt16(d[d.startIndex + offset]) | (UInt16(d[d.startIndex + offset + 1]) << 8)
    }

    static func u32(_ d: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | (UInt32(d[d.startIndex + offset + $1]) << ($1 * 8)) }
    }

    static func append16(_ v: UInt16, to d: inout Data) {
        d.append(UInt8(truncatingIfNeeded: v))
        d.append(UInt8(truncatingIfNeeded: v >> 8))
    }

    static func append32(_ v: UInt32, to d: inout Data) {
        for shift in stride(from: 0, to: 32, by: 8) {
            d.append(UInt8(truncatingIfNeeded: v >> shift))
        }
    }

    static func encodeControl(_ command: UInt32, identifier: UInt32 = 0, payload: Data = Data()) -> Data {
        let len = UInt32(16 + payload.count)
        var out = Data(capacity: Int(len))
        append32(command, to: &out)
        append32(len, to: &out)
        append32(command ^ len, to: &out)
        append32(identifier, to: &out)
        out.append(payload)
        return out
    }

    static func decodeControlLength(header: Data) throws -> Int {
        guard header.count == 16 else { throw CastError.reason("控制头长度不足") }
        let cmd = u32(header, 0)
        let len = Int(u32(header, 4))
        let xorCheck = u32(header, 8)
        guard (16...maxControlBytes).contains(len), xorCheck == (cmd ^ UInt32(len)) else {
            throw CastError.reason("控制帧头校验失败")
        }
        return len - 16
    }

    static func encodeAux(_ command: UInt16, token: UInt32 = 0, payload: Data = Data()) -> Data {
        var out = Data(capacity: 8 + payload.count)
        append16(command, to: &out)
        append16(UInt16(payload.count), to: &out)
        append32(token, to: &out)
        out.append(payload)
        return out
    }

    static func encodeVideoPacket(accessUnit: Data?, includeFirstPrefix: Bool) -> Data {
        guard let accessUnit, !accessUnit.isEmpty else {
            return Data([0, 0, 0, 0])
        }
        var out = Data(count: includeFirstPrefix ? 8 : 0)
        append32(UInt32(accessUnit.count), to: &out)
        out.append(accessUnit)
        return out
    }

    static func encodeJSON(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func decodeJSON(_ data: Data) throws -> [String: Any] {
        var trimmed = data
        while trimmed.last == 0 { trimmed.removeLast() }
        guard let obj = try JSONSerialization.jsonObject(with: trimmed) as? [String: Any] else {
            throw CastError.reason("控制 JSON 无效")
        }
        return obj
    }

    /// 将 VideoToolbox AVCC 长度前缀 NAL 转为 Annex B 起始码流
    static func avccToAnnexB(_ input: Data, lengthBytes: Int = 4) throws -> Data {
        guard !input.isEmpty, input.count <= maxFrameBytes, (1...4).contains(lengthBytes) else {
            throw CastError.reason("H.264 帧数据无效")
        }
        var out = Data()
        var offset = 0
        while offset + lengthBytes <= input.count {
            var nalLen = 0
            for i in 0..<lengthBytes {
                nalLen = (nalLen << 8) | Int(input[input.startIndex + offset + i])
            }
            offset += lengthBytes
            guard nalLen > 0, offset + nalLen <= input.count else {
                throw CastError.reason("AVCC NAL 边界损坏")
            }
            out.append(startCode)
            out.append(input.subdata(in: (input.startIndex + offset)..<(input.startIndex + offset + nalLen)))
            offset += nalLen
        }
        guard !out.isEmpty else { throw CastError.reason("未提取到有效 NAL") }
        return out
    }

    static func buildAccessUnit(annexB: Data, sps: Data, pps: Data) -> (data: Data, isKeyframe: Bool) {
        let types = extractNALTypes(annexB)
        let isIDR = types.contains(5)
        var out = types.contains(9) ? Data() : audNAL
        if isIDR {
            if !types.contains(7) { out.append(sps) }
            if !types.contains(8) { out.append(pps) }
        }
        out.append(annexB)
        return (out, isIDR)
    }

    private static func extractNALTypes(_ data: Data) -> Set<UInt8> {
        var types: Set<UInt8> = []
        var i = 0
        let base = data.startIndex
        while i + 3 < data.count {
            if data[base + i] == 0 && data[base + i + 1] == 0 {
                var header = 0
                if data[base + i + 2] == 1 { header = 3 }
                else if i + 4 < data.count && data[base + i + 2] == 0 && data[base + i + 3] == 1 { header = 4 }
                if header > 0 && i + header < data.count {
                    types.insert(data[base + i + header] & 0x1F)
                    i += header
                    continue
                }
            }
            i += 1
        }
        return types
    }
}
