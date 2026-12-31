import Foundation

/// 跨启动 CarPlay 会话恢复台账（对齐 ZEENO-1.0.33 v2.1.34）：
/// 避免上次异常断开/未收 0x4304 导致 iOS 把原端点锁成僵尸会话、后续启动永远连不上 7000 端口。
private struct CarPlayRecoveryLedger {
    private static let prefix = "zeeho.carplay.recovery."

    var wasLive: Bool
    var deviceSeed: Int
    var lastDeviceID: String
    var lastName: String
    var lastRotation: Int

    static func load() -> CarPlayRecoveryLedger {
        let d = UserDefaults.standard
        return CarPlayRecoveryLedger(
            wasLive: d.bool(forKey: prefix + "wasLive"),
            deviceSeed: d.integer(forKey: prefix + "deviceSeed"),
            lastDeviceID: d.string(forKey: prefix + "lastDeviceID") ?? "",
            lastName: d.string(forKey: prefix + "lastName") ?? "",
            lastRotation: d.integer(forKey: prefix + "lastRotation")
        )
    }

    func save() {
        let d = UserDefaults.standard
        d.set(wasLive, forKey: Self.prefix + "wasLive")
        d.set(deviceSeed, forKey: Self.prefix + "deviceSeed")
        d.set(lastDeviceID, forKey: Self.prefix + "lastDeviceID")
        d.set(lastName, forKey: Self.prefix + "lastName")
        d.set(lastRotation, forKey: Self.prefix + "lastRotation")
    }

    static func markAttached(deviceID: String, name: String, rotation: Int) {
        var l = load()
        l.lastDeviceID = deviceID
        l.lastName = name
        l.lastRotation = rotation
        l.save()
    }

    static func markHealthy() {
        var l = load()
        l.wasLive = true
        l.deviceSeed = 0
        l.save()
    }

    static func markStopAcked() {
        var l = load()
        l.wasLive = false
        l.deviceSeed = 0
        l.lastDeviceID = ""
        l.lastName = ""
        l.lastRotation = 0
        l.save()
    }

    static func markFailure() {
        var l = load()
        l.wasLive = true
        l.deviceSeed = (l.deviceSeed + 1) % 16
        l.save()
    }
}

/// 后台队列运行的本机 iAP2 配件探针（对齐 ZEENO-1.0.33）：
/// 1) 优先走本机回环 127.0.0.1 启动 CarPlay，不依赖车机热点，并自动与局域网 IP 交替重试；
/// 2) 当 Wi-Fi SSID 为空或密码格式不完整时自动跳过 Wi-Fi 组（不再抛 malformed 报错中断）；
/// 3) 支持 0x4303/0x4304 干净清场与多轮端点 MAC 轮换恢复。
final class SameDeviceProbe {
    private let queue = DispatchQueue(label: "io.github.Tam.zeehocoui.samedevice", qos: .userInitiated)
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var carPlayRequestStarted = false
    private var milestone: CarPlayMediaSession.StartupMilestone?
    private var controlVerified = false
    private var receivedVideo = false
    private var expectsLocalControl = true

    private let maxAttempts = 4
    private var attemptIndex = 0
    private var rotationBase = 0
    private var identityRotation = 0
    private var baseDeviceID = ""
    private var activeDeviceID = ""
    private var baseName = ""
    private var activeName = ""
    private var reuseDeviceID = ""
    private var reuseName = ""
    private var reuseRotation = 0
    private var reusingPreviousIdentity = false
    private var stopToken: UUID?
    private var stopAckHandler: (() -> Void)?

    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?

    deinit { transport.stop() }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        queue.async { [weak self] in
            self?.startOnQueue(configuration: configuration, identity: identity, expectsLocalControl: expectsLocalControl)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.active, self.linked || self.requested || self.controlVerified else {
                self.stopOnQueue()
                return
            }
            self.requestSessionStop(timeout: 2.0) { [weak self] acked in
                guard let self else { return }
                if acked {
                    CarPlayRecoveryLedger.markStopAcked()
                    self.emitLog("系统已确认 CarPlay 会话结束（0x4304）")
                }
                self.stopOnQueue()
            }
        }
    }

    func noteStartupMilestone(_ next: CarPlayMediaSession.StartupMilestone) {
        queue.async { [weak self] in
            guard let self, self.active, self.expectsLocalControl, !self.receivedVideo,
                  next.rawValue > (self.milestone?.rawValue ?? -1) else { return }
            self.milestone = next
        }
    }

    func didVerifyControl() {
        queue.async { [weak self] in
            guard let self, self.active, !self.controlVerified else { return }
            self.controlVerified = true
            CarPlayRecoveryLedger.markHealthy()
            self.stage("CarPlay 控制连接已验证（第 \(self.attemptIndex + 1) 轮），等待视频画面")
        }
    }

    func didReceiveVideo() {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            self.receivedVideo = true
        }
    }

    private func startOnQueue(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool) {
        stopOnQueue()
        active = true
        self.identity = identity
        self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        self.baseDeviceID = configuration.deviceID
        self.baseName = configuration.name
        self.attemptIndex = 0

        let ledger = CarPlayRecoveryLedger.load()
        rotationBase = ledger.wasLive ? max(ledger.deviceSeed, 0) + 1 : 0
        reuseDeviceID = ledger.wasLive ? ledger.lastDeviceID : ""
        reuseName = ledger.lastName
        reuseRotation = ledger.lastRotation

        emitLog("本机 CoreAccessories 环境：\(DirectAccessoryTransport.environmentSummary())")
        beginAttempt()
    }

    private func beginAttempt() {
        guard active, let configuration, identity != nil else { return }
        let run = UUID()
        generation = run
        transport.onData = nil
        transport.stop()
        parser = IAP2Parser()
        messageBytes = Data()
        sequence = 0x10
        acknowledgement = 0
        session = 1
        lastPayloadSequence = nil
        linked = false
        authenticated = false
        identified = false
        requested = false
        carPlayRequestStarted = false
        controlVerified = false
        receivedVideo = false
        milestone = nil
        stopToken = nil
        stopAckHandler = nil

        if attemptIndex == 0, !reuseDeviceID.isEmpty {
            reusingPreviousIdentity = true
            identityRotation = reuseRotation
            activeDeviceID = reuseDeviceID
            activeName = reuseName.isEmpty ? baseName : reuseName
        } else {
            reusingPreviousIdentity = false
            identityRotation = rotationBase + attemptIndex
            activeDeviceID = Self.rotatedDeviceID(baseDeviceID, rotation: identityRotation)
            activeName = baseName
        }
        CarPlayRecoveryLedger.markAttached(deviceID: activeDeviceID, name: activeName, rotation: identityRotation)

        let hasRealWifi = !configuration.address.isEmpty && configuration.address != "127.0.0.1"
        // 四通道智能握手矩阵（优先 127.0.0.1 纯回环，绝不先发 Wi-Fi channel 36 干扰车机 2.4G 热点！）：
        // 第 1 轮：Wi-Fi WirelessCarPlay(type=2) + 127.0.0.1 本机回环（免 Wi-Fi TLV，首连最快）
        // 第 2 轮：虚拟直连通道(type=8) + 127.0.0.1 本机回环
        // 第 3 轮：Wi-Fi WirelessCarPlay(type=2) + 真实局域网 IP（免 Wi-Fi TLV，不触发系统重切信道）
        // 第 4 轮：Wi-Fi WirelessCarPlay(type=2) + 真实局域网 IP + Wi-Fi TLV（兜底旧系统路径）
        let transportType: UInt = (attemptIndex == 1) ? 8 : 2
        let targetAddr = sessionAddress(configuration)
        let modeDesc = "T\(transportType)·\(targetAddr == "127.0.0.1" ? "127.0.0.1 回环" : targetAddr)"
        transport.onData = { [weak self] data in
            self?.queue.async { [weak self] in
                self?.receive(data)
            }
        }
        do {
            try transport.start(withIdentifier: activeDeviceID, transportType: transportType)
            stage("已创建本机配件端点（第 \(attemptIndex + 1)/\(maxAttempts) 轮 · \(modeDesc)），等待 iOS 响应 iAP2")
            try transport.send(IAP2Packet.presence)
            queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                                         payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch {
                    self.finish("本机传输写入失败：\(error.localizedDescription)")
                }
            }
            // 快速无响应检测：若 5 秒内系统连 iAP2 链路(SYN) 都未回应，立刻切换下一通道，避免卡死 50 秒假握手
            queue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.linked, !self.controlVerified else { return }
                self.emitLog("第 \(self.attemptIndex + 1) 轮（\(modeDesc)）5 秒未收到 iOS iAP2 链路应答，快速切换通道")
                self.handleControlTimeout(run)
            }
            let controlTimeout: TimeInterval = (attemptIndex < 2) ? 11.0 : 12.0
            queue.asyncAfter(deadline: .now() + controlTimeout) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.controlVerified else { return }
                self.handleControlTimeout(run)
            }
            _ = hasRealWifi
        } catch {
            finish("本机配件传输失败：\(error.localizedDescription)")
        }
    }

    private func handleControlTimeout(_ run: UUID) {
        guard active, generation == run, expectsLocalControl, !controlVerified else { return }
        emitLog("第 \(attemptIndex + 1)/\(maxAttempts) 轮超时（链路=\(linked ? "通" : "无")，认证=\(authenticated ? "通" : "无")，识别=\(identified ? "通" : "无")，0x4301=\(requested ? "已发" : "未发")）")
        guard attemptIndex + 1 < maxAttempts else {
            if !linked {
                finish("iOS 未响应本机 iAP2 虚拟配件（4 轮均无链路应答）。这通常是因为全能签/个人签名证书缺少 CoreAccessories 私有权限（仅巨魔或特权签名可拉起本机 CarPlay）；极核仪表投屏导航与屏幕镜像不受影响。")
            } else {
                finish("CarPlay 控制连接未建立（链路=通，认证=\(authenticated ? "通" : "无")，识别=\(identified ? "通" : "无")，0x4301=\(requested ? "已发" : "未发")）。请检查车机 Wi-Fi 名称与密码后重试。")
            }
            return
        }
        attemptIndex += 1
        stage("正在清场并切换通道重试 CarPlay（第 \(attemptIndex + 1)/\(maxAttempts) 轮）…")
        requestSessionStop(timeout: 1.5) { [weak self] _ in
            guard let self, self.active else { return }
            self.beginAttempt()
        }
    }

    private func requestSessionStop(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        guard active, linked || requested else {
            completion(false)
            return
        }
        guard (try? send(IAP2Message(id: 0x4303, parameters: []))) != nil else {
            completion(false)
            return
        }
        let token = UUID()
        stopToken = token
        stopAckHandler = { [weak self] in
            guard let self, self.stopToken == token else { return }
            self.stopToken = nil
            self.stopAckHandler = nil
            completion(true)
        }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, self.stopToken == token else { return }
            self.stopToken = nil
            self.stopAckHandler = nil
            completion(false)
        }
    }

    private func stopOnQueue() {
        active = false
        generation = UUID()
        transport.onData = nil
        transport.stop()
        parser = IAP2Parser()
        identity = nil
        configuration = nil
        messageBytes = Data()
        sequence = 0x10
        acknowledgement = 0
        session = 1
        lastPayloadSequence = nil
        linked = false
        authenticated = false
        identified = false
        requested = false
        carPlayRequestStarted = false
        controlVerified = false
        receivedVideo = false
        milestone = nil
        stopToken = nil
        stopAckHandler = nil
    }

    private func sessionAddress(_ configuration: ReceiverConfiguration) -> String {
        guard expectsLocalControl else { return configuration.address }
        let hasRealWifi = !configuration.address.isEmpty && configuration.address != "127.0.0.1"
        // 第 1/2 轮 (0, 1) 优先走 127.0.0.1 本机回环；第 3/4 轮 (2, 3) 再尝试真实 Wi-Fi IPv4
        if attemptIndex >= 2 && hasRealWifi {
            return configuration.address
        }
        return "127.0.0.1"
    }

    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let address = sessionAddress(configuration)
        let cleanSsid = configuration.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPwd = configuration.password.trimmingCharacters(in: .whitespacesAndNewlines)
        // 仅在第 4 轮兜底才携带 Wi-Fi TLV，前 3 轮省略 Wi-Fi 组以防 iOS 尝试按信道 36 重新关联车机 2.4G 热点导致断连
        let validPwd = cleanPwd.isEmpty || (8...63).contains(cleanPwd.utf8.count)
        let wifi: AccessoryMessages.WiFi?
        if attemptIndex == 3 && !cleanSsid.isEmpty && (1...32).contains(cleanSsid.utf8.count) && validPwd && address != "127.0.0.1" {
            wifi = try? AccessoryMessages.WiFi(ssid: cleanSsid, password: cleanPwd, channel: configuration.wifiChannel)
        } else {
            wifi = nil
        }
        try send(AccessoryMessages.startSession(
            address: address,
            port: configuration.port,
            deviceID: activeDeviceID,
            wifi: wifi
        ))
        emitLog("已发送 0x4301 启动 CarPlay：\(address):\(configuration.port)（Wi-Fi 组=\(wifi != nil ? cleanSsid : "省略/回环模式")）")
    }

    private static func rotatedDeviceID(_ base: String, rotation: Int) -> String {
        guard rotation > 0 else { return base }
        var parts = base.split(separator: ":").map(String.init)
        guard parts.count == 6, let tail = UInt8(parts[5], radix: 16) else { return base }
        let delta = UInt8(((rotation - 1) % 3) + 1)
        parts[5] = String(format: "%02X", tail ^ delta)
        return parts.joined(separator: ":")
    }

    private func emitLog(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onLog?(message) }
    }

    private func stage(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(message)
            self?.onStage?(message)
        }
    }

    private func finish(_ message: String) {
        if linked || requested || controlVerified {
            CarPlayRecoveryLedger.markFailure()
        }
        stopOnQueue()
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(message)
            self?.onFinished?(message)
        }
    }

    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }

    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
                                      session: session, payload: message.encoded()).encoded())
        emitLog(String(format: "发送 iAP2 消息 0x%04X", message.id))
    }

    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence:
                    emitLog("本机 iOS 服务已响应 iAP2 在线探测")
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed("iOS 重置了 iAP2 链路") }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed("iAP2 SYN 长度不足") }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true
                        try ack()
                        stage("本机 iAP2 链路已连接，正在进行配件认证")
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded("iAP2 控制消息重组") }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed("控制消息长度") }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch {
            finish("本机配件会话失败：\(error.localizedDescription)")
        }
    }

    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        emitLog(String(format: "收到 iAP2 消息 0x%04X", message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed("缺少认证挑战") }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04:
            finish("iOS 拒绝了配件认证（0xAA04）")
        case 0xaa05:
            authenticated = true
            stage("iOS 已接受配件认证")
        case 0x1d00:
            try send(AccessoryMessages.identification(
                name: activeName,
                deviceID: activeDeviceID,
                serial: String(format: "SN%06d", attemptIndex + 1)
            ))
        case 0x1d02:
            identified = true
            stage("iOS 已接受配件识别，等待 CarPlay 可用通知")
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish("iOS 拒绝了配件识别（0x1D03）：\(rejected)")
        case 0x4302:
            let detail = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            emitLog("收到 CarPlay 会话响应 0x4302：\(detail)")
        case 0x4304:
            let handler = stopAckHandler
            stopAckHandler = nil
            handler?()
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed("认证或识别完成前收到 CarPlay 可用通知") }
            if controlVerified || carPlayRequestStarted { return }
            carPlayRequestStarted = true
            if reusingPreviousIdentity {
                emitLog("沿用上次端点：先发 0x4303 清场旧会话…")
                requestSessionStop(timeout: 2.0) { [weak self] acked in
                    guard let self, self.active else { return }
                    if acked { CarPlayRecoveryLedger.markStopAcked() }
                    do { try self.sendStartRequests(configuration) }
                    catch { self.finish("CarPlay 启动请求失败：\(error.localizedDescription)") }
                }
            } else {
                try sendStartRequests(configuration)
            }
        default:
            emitLog(String(format: "未处理的配件消息 0x%04X", message.id))
        }
    }

    private func sendStartRequests(_ configuration: ReceiverConfiguration) throws {
        guard !requested else { return }
        reusingPreviousIdentity = false
        try requestSession(configuration)
        if expectsLocalControl {
            let run = generation
            for delay in [2.2, 4.8] {
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.active, self.generation == run, !self.controlVerified else { return }
                    do { try self.requestSession(configuration) }
                    catch { self.finish("会话重试失败：\(error.localizedDescription)") }
                }
            }
        }
        requested = true
        let addr = sessionAddress(configuration)
        stage("已请求在 \(addr):\(configuration.port) 启动 CarPlay，等待 iPhone 控制连接")
    }
}
