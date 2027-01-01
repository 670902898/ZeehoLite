import Foundation
import Security

/// 跨启动 CarPlay 会话恢复台账：
/// 记录上次真正用于建端点的 deviceID / 名称 / 轮次，以及是否拿到系统 0x4304 确认。
/// - 异常退出或超时后保留脏标记与累加 deviceSeed；
/// - 下次启动第 1 轮先回原端点发 0x4303 清场旧会话，后续轮次立即轮换全新配件标识，避免卡死在 iOS 僵死会话缓存里。
private struct CarPlayRecoveryLedger {
    private static let prefix = "zeeho.carplay.recovery.v2."

    var wasLive: Bool
    var softStop: Bool
    var stopUnacked: Bool
    var round: Int
    var deviceSeed: Int
    var lastDeviceID: String
    var lastName: String
    var lastRotation: Int

    static func load() -> CarPlayRecoveryLedger {
        let d = UserDefaults.standard
        return CarPlayRecoveryLedger(
            wasLive: d.bool(forKey: prefix + "wasLive"),
            softStop: d.bool(forKey: prefix + "softStop"),
            stopUnacked: d.bool(forKey: prefix + "stopUnacked"),
            round: d.integer(forKey: prefix + "round"),
            deviceSeed: d.integer(forKey: prefix + "deviceSeed"),
            lastDeviceID: d.string(forKey: prefix + "lastDeviceID") ?? "",
            lastName: d.string(forKey: prefix + "lastName") ?? "",
            lastRotation: d.integer(forKey: prefix + "lastRotation")
        )
    }

    func save() {
        let d = UserDefaults.standard
        d.set(wasLive, forKey: Self.prefix + "wasLive")
        d.set(softStop, forKey: Self.prefix + "softStop")
        d.set(stopUnacked, forKey: Self.prefix + "stopUnacked")
        d.set(round, forKey: Self.prefix + "round")
        d.set(deviceSeed, forKey: Self.prefix + "deviceSeed")
        d.set(lastDeviceID, forKey: Self.prefix + "lastDeviceID")
        d.set(lastName, forKey: Self.prefix + "lastName")
        d.set(lastRotation, forKey: Self.prefix + "lastRotation")
    }

    static func markAttached(deviceID: String, name: String, rotation: Int) {
        var ledger = load()
        ledger.lastDeviceID = deviceID
        ledger.lastName = name
        ledger.lastRotation = rotation
        ledger.save()
    }

    static func markHealthy() {
        var ledger = load()
        ledger.wasLive = true
        ledger.softStop = false
        ledger.stopUnacked = false
        ledger.round = 0
        ledger.deviceSeed = 0
        ledger.save()
    }

    static func markStopRequested() {
        var ledger = load()
        ledger.softStop = true
        ledger.stopUnacked = true
        ledger.save()
    }

    static func markCleanStop() {
        var ledger = load()
        ledger.wasLive = false
        ledger.softStop = false
        ledger.stopUnacked = false
        ledger.round = 0
        ledger.deviceSeed = 0
        ledger.lastDeviceID = ""
        ledger.lastName = ""
        ledger.lastRotation = 0
        ledger.save()
    }

    static func markStopUnacked() {
        var ledger = load()
        ledger.wasLive = true
        ledger.softStop = true
        ledger.stopUnacked = true
        ledger.save()
    }

    static func markFailure() {
        var ledger = load()
        ledger.wasLive = true
        ledger.softStop = false
        ledger.round += 1
        ledger.deviceSeed += 1
        ledger.save()
    }
}

/// 本机 iAP2 虚拟配件探针：
/// - 0x4301 始终携带当前热点 Wi-Fi 凭证组（有有效 SSID/密码时，无论走 127.0.0.1 回环还是真实局域网 IP 均带上 Wi-Fi TLV，防止 iOS WirelessCarPlay 静默忽略）；
/// - 按「127.0.0.1 回环 → 真实 Wi-Fi IP → 127.0.0.1 回环（新身份）→ 真实 Wi-Fi IP（新身份）」4 轮交替协商；
/// - 异常收尾后自动走「先回旧端点 0x4303 清场 → 再换新端点」防僵死恢复链。
final class SameDeviceProbe {
    private struct AttemptPlan {
        let transportType: UInt
        let address: String
        let includeWifiTLV: Bool
        let label: String
        let stopTimeout: TimeInterval
        let timeoutSeconds: TimeInterval
    }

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
    private var controlConnected = false
    private var controlVerified = false
    private var receivedVideo = false
    private var expectsLocalControl = true

    private var plans: [AttemptPlan] = []
    private var attemptIndex = 0
    private var baseDeviceID = ""
    private var baseName = ""
    private var activeDeviceID = ""
    private var activeName = ""
    private var identityRotation = 0
    private var rotationBase = 0
    private var recoveringFromAbnormalEnd = false
    private var rotatesName = false
    private var reuseDeviceID = ""
    private var reuseName = ""
    private var reuseRotation = 0
    private var reusingPreviousIdentity = false
    private var lastReceivedID = ""
    private var stopToken: UUID?
    private var stopAckHandler: (() -> Void)?
    private var teardownToken: UUID?

    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?
    var onSelfProbe: ((@escaping (Bool) -> Void) -> Void)?

    deinit { transport.stop() }

    /// 手动重置 CarPlay 虚拟配件身份与恢复台账（在系统 CarPlay 缓存僵死时一键换全新配件 MAC）
    static func resetAccessoryIdentity() {
        CarPlayRecoveryLedger.markCleanStop()
        var random = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        random[0] = (random[0] | 2) & 0xFE
        let freshID = random.map { String(format: "%02X", $0) }.joined(separator: ":")
        UserDefaults.standard.set(freshID, forKey: "receiverDeviceID")
    }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        let launch: () -> Void = { [weak self] in
            guard let self else { return }
            self.startOnMain(configuration: configuration, identity: identity, expectsLocalControl: expectsLocalControl)
        }
        if Thread.isMainThread { launch() } else { DispatchQueue.main.async(execute: launch) }
    }

    func stop() {
        let halt: () -> Void = { [weak self] in
            guard let self else { return }
            guard self.active, self.linked || self.requested || self.controlConnected || self.controlVerified else {
                self.stopOnMain()
                return
            }
            CarPlayRecoveryLedger.markStopRequested()
            self.requestSessionStop(timeout: 2.5, repeats: true) { [weak self] acked in
                guard let self else { return }
                if acked {
                    CarPlayRecoveryLedger.markCleanStop()
                    self.emitLog("系统已确认 CarPlay 会话结束（0x4304）")
                } else {
                    CarPlayRecoveryLedger.markStopUnacked()
                    self.emitLog("已发出 0x4303，未收到 0x4304 确认，下次启动将自动清场")
                }
                self.stopOnMain()
            }
        }
        if Thread.isMainThread { halt() } else { DispatchQueue.main.async(execute: halt) }
    }

    func noteStartupMilestone(_ next: CarPlayMediaSession.StartupMilestone) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active, self.expectsLocalControl, !self.receivedVideo,
                  next.rawValue > (self.milestone?.rawValue ?? -1) else { return }
            self.milestone = next
        }
    }

    /// TCP 控制连接一建立即止损取消超时重试，避免在 Pair-Verify 完成前被超时定时器误杀
    func didConnectControl() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active, !self.controlConnected else { return }
            self.controlConnected = true
            self.recoveringFromAbnormalEnd = false
            CarPlayRecoveryLedger.markHealthy()
            self.stage("CarPlay 控制连接已建立（第 \(self.attemptIndex + 1)/\(self.plans.count) 轮 · 身份 #\(self.identityRotation)），正在加密校验")
        }
    }

    func didVerifyControl() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active, !self.controlVerified else { return }
            self.controlConnected = true
            self.controlVerified = true
            self.recoveringFromAbnormalEnd = false
            CarPlayRecoveryLedger.markHealthy()
            self.stage("CarPlay 控制连接已通过验证（第 \(self.attemptIndex + 1) 轮），等待视频画面")
        }
    }

    func didReceiveVideo() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.receivedVideo = true
        }
    }

    private func startOnMain(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool) {
        stopOnMain()
        active = true
        self.identity = identity
        self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        self.baseDeviceID = configuration.deviceID
        self.baseName = configuration.name
        self.attemptIndex = 0

        let ledger = CarPlayRecoveryLedger.load()
        self.recoveringFromAbnormalEnd = ledger.wasLive
        self.rotatesName = ledger.wasLive && !ledger.softStop
        self.rotationBase = recoveringFromAbnormalEnd ? max(ledger.deviceSeed, 0) + 1 : 0
        self.reuseDeviceID = recoveringFromAbnormalEnd ? ledger.lastDeviceID : ""
        self.reuseName = ledger.lastName
        self.reuseRotation = ledger.lastRotation

        self.plans = Self.buildPlans(configuration: configuration, expectsLocalControl: expectsLocalControl)
        emitLog("本机 CoreAccessories 环境：\(DirectAccessoryTransport.environmentSummary())")
        if recoveringFromAbnormalEnd {
            emitLog("检测到上次 CarPlay 未完整收尾（连续失败 \(ledger.round) 轮），先清场旧端点并在重试时自动轮换新身份")
        }
        emitLog("CarPlay 握手计划共 \(plans.count) 轮，首轮：\(plans.first?.label ?? "默认")")
        beginAttempt()
    }

    private static func buildPlans(configuration: ReceiverConfiguration, expectsLocalControl: Bool) -> [AttemptPlan] {
        let hasRealWifi = !configuration.address.isEmpty && configuration.address != "127.0.0.1"
        let cleanSsid = configuration.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPwd = configuration.password.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasValidWifi = !cleanSsid.isEmpty && (1...32).contains(cleanSsid.utf8.count)
            && (cleanPwd.isEmpty || (8...63).contains(cleanPwd.utf8.count))

        if !expectsLocalControl {
            return [AttemptPlan(
                transportType: 2,
                address: configuration.address,
                includeWifiTLV: hasValidWifi,
                label: "T2·\(configuration.address)",
                stopTimeout: 2.5,
                timeoutSeconds: 30.0
            )]
        }

        let wifiTag = hasValidWifi ? "+WiFi(\(cleanSsid))" : "·无WiFi组"
        var list: [AttemptPlan] = []

        // 第 1 轮：本机回环 127.0.0.1 + Wi-Fi 凭证组（实车验证最快路径：媒体与热点路由解耦，同时满足 iOS 0x4301 Wi-Fi TLV 必填校验）
        list.append(AttemptPlan(
            transportType: 2,
            address: "127.0.0.1",
            includeWifiTLV: hasValidWifi,
            label: "T2·127.0.0.1回环\(wifiTag)",
            stopTimeout: 3.0,
            timeoutSeconds: 12.0
        ))

        if hasRealWifi {
            // 第 2 轮：真实局域网 IP + Wi-Fi 凭证组
            list.append(AttemptPlan(
                transportType: 2,
                address: configuration.address,
                includeWifiTLV: hasValidWifi,
                label: "T2·\(configuration.address)\(wifiTag)",
                stopTimeout: 3.5,
                timeoutSeconds: 12.0
            ))
        }

        // 第 3 轮：新身份 + 127.0.0.1 回环 + Wi-Fi 凭证组
        list.append(AttemptPlan(
            transportType: 2,
            address: "127.0.0.1",
            includeWifiTLV: hasValidWifi,
            label: "T2·127.0.0.1新身份\(wifiTag)",
            stopTimeout: 4.0,
            timeoutSeconds: 15.0
        ))

        if hasRealWifi {
            // 第 4 轮：新身份 + 真实局域网 IP + Wi-Fi 凭证组
            list.append(AttemptPlan(
                transportType: 2,
                address: configuration.address,
                includeWifiTLV: hasValidWifi,
                label: "T2·\(configuration.address)新身份\(wifiTag)",
                stopTimeout: 4.0,
                timeoutSeconds: 15.0
            ))
        } else {
            list.append(AttemptPlan(
                transportType: 8,
                address: "127.0.0.1",
                includeWifiTLV: hasValidWifi,
                label: "T8·127.0.0.1虚拟通道",
                stopTimeout: 4.0,
                timeoutSeconds: 14.0
            ))
        }

        return list
    }

    private func beginAttempt() {
        guard active, let configuration, identity != nil, attemptIndex < plans.count else { return }
        let plan = plans[attemptIndex]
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
        controlConnected = false
        controlVerified = false
        receivedVideo = false
        milestone = nil
        lastReceivedID = ""
        stopToken = nil
        stopAckHandler = nil
        teardownToken = nil
        reusingPreviousIdentity = false

        if attemptIndex == 0, !reuseDeviceID.isEmpty {
            // 上次会话未收到 0x4304：第 1 轮先回到原端点向系统发 0x4303 清旧账
            reusingPreviousIdentity = true
            identityRotation = reuseRotation
            activeDeviceID = reuseDeviceID
            activeName = reuseName.isEmpty ? baseName : reuseName
        } else {
            identityRotation = rotationBase + attemptIndex
            activeDeviceID = Self.rotatedDeviceID(baseDeviceID, rotation: identityRotation)
            activeName = Self.rotatedName(baseName, rotation: identityRotation, visible: rotatesName)
        }
        CarPlayRecoveryLedger.markAttached(deviceID: activeDeviceID, name: activeName, rotation: identityRotation)

        transport.onData = { [weak self] data in
            self?.receive(data)
        }
        do {
            try transport.start(withIdentifier: activeDeviceID, transportType: plan.transportType)
            stage("已创建本机配件端点（第 \(attemptIndex + 1)/\(plans.count) 轮 · 身份 #\(identityRotation) · \(plan.label)）")
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                                         payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch {
                    self.finish("本机传输写入失败：\(error.localizedDescription)")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.linked, !self.controlConnected else { return }
                self.emitLog("第 \(self.attemptIndex + 1) 轮（\(plan.label)）6 秒无 iAP2 链路应答，切换通道重试")
                self.handleControlTimeout(run)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + plan.timeoutSeconds) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.controlConnected else { return }
                self.handleControlTimeout(run)
            }
        } catch {
            finish("本机配件传输失败：\(error.localizedDescription)")
        }
    }

    private func handleControlTimeout(_ run: UUID) {
        guard active, generation == run, expectsLocalControl, !controlConnected else { return }
        emitLog("第 \(attemptIndex + 1)/\(plans.count) 轮超时（身份 #\(identityRotation) · 链路=\(linked ? "通" : "无")，认证=\(authenticated ? "通" : "无")，识别=\(identified ? "通" : "无")，0x4301=\(requested ? "已发" : "未发")，最近收=\(lastReceivedID.isEmpty ? "无" : lastReceivedID)）")
        if attemptIndex == 0, let probe = onSelfProbe {
            probe { [weak self] ok in
                self?.emitLog(ok
                    ? "RTSP 监听器自连自检成功（127.0.0.1 正常 accept）"
                    : "RTSP 监听器自连自检失败，请确认本地网络权限已开启")
            }
        }
        guard attemptIndex + 1 < plans.count else {
            if !linked {
                finish("iOS 未响应本机 iAP2 虚拟配件（\(plans.count) 轮均无链路应答）。请在系统设置确认「通用 → CarPlay 车载」与本地网络权限已开启。")
            } else {
                finish("CarPlay 控制连接未建立（认证/识别已通过，已连续 \(plans.count) 轮切换身份与地址）。建议在「CarPlay 设置」点击「重置 CarPlay 配件身份」或重启手机后重试。")
            }
            return
        }
        attemptIndex += 1
        let nextPlan = plans[attemptIndex]
        stage("正在清场并切换通道重试 CarPlay（第 \(attemptIndex + 1)/\(plans.count) 轮 · \(nextPlan.label)）…")
        let token = UUID()
        teardownToken = token
        generation = token
        requestSessionStop(timeout: min(2.5, nextPlan.stopTimeout), repeats: true) { [weak self] acked in
            guard let self, self.active, self.teardownToken == token else { return }
            self.teardownToken = nil
            if acked {
                self.emitLog("系统已确认清场旧 CarPlay 会话（0x4304）")
            }
            self.beginAttempt()
        }
    }

    private func requestSessionStop(timeout: TimeInterval, repeats: Bool = false, completion: @escaping (Bool) -> Void) {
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
        if repeats {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self, self.active, self.stopToken == token else { return }
                _ = try? self.send(IAP2Message(id: 0x4303, parameters: []))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, self.stopToken == token else { return }
            self.stopToken = nil
            self.stopAckHandler = nil
            completion(false)
        }
    }

    private func stopOnMain() {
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
        controlConnected = false
        controlVerified = false
        receivedVideo = false
        milestone = nil
        reusingPreviousIdentity = false
        lastReceivedID = ""
        stopToken = nil
        stopAckHandler = nil
        teardownToken = nil
    }

    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        guard attemptIndex < plans.count else { return }
        let plan = plans[attemptIndex]
        let cleanSsid = configuration.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPwd = configuration.password.trimmingCharacters(in: .whitespacesAndNewlines)
        let wifi: AccessoryMessages.WiFi?
        if plan.includeWifiTLV && !cleanSsid.isEmpty {
            wifi = try? AccessoryMessages.WiFi(ssid: cleanSsid, password: cleanPwd, channel: configuration.wifiChannel)
        } else {
            wifi = nil
        }
        try send(AccessoryMessages.startSession(
            address: plan.address,
            port: configuration.port,
            deviceID: activeDeviceID,
            wifi: wifi
        ))
        emitLog("已发送 0x4301 启动 CarPlay：\(plan.address):\(configuration.port)（Wi-Fi 组=\(wifi != nil ? cleanSsid : "省略")）")
    }

    private static func rotatedDeviceID(_ base: String, rotation: Int) -> String {
        guard rotation > 0 else { return base }
        var parts = base.split(separator: ":").map(String.init)
        guard parts.count == 6, let tail = UInt8(parts[5], radix: 16) else { return base }
        let delta = UInt8(((rotation - 1) % 250) + 1)
        parts[5] = String(format: "%02X", tail ^ delta)
        return parts.joined(separator: ":")
    }

    private static func rotatedName(_ base: String, rotation: Int, visible: Bool) -> String {
        guard visible, rotation > 0 else { return base }
        return "\(base) R\(rotation)"
    }

    private func emitLog(_ message: String) {
        onLog?(message)
    }

    private func stage(_ message: String) {
        onLog?(message)
        onStage?(message)
    }

    private func finish(_ message: String) {
        let dirty = linked || requested || controlConnected || controlVerified
        if dirty {
            CarPlayRecoveryLedger.markFailure()
        }
        stopOnMain()
        onLog?(message)
        onFinished?(message)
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
        lastReceivedID = String(format: "0x%04X", message.id)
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
            stage("iOS 已接受配件识别（\(activeName) · 身份 #\(identityRotation)），等待 CarPlay 可用通知")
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
            if controlConnected || carPlayRequestStarted { return }
            carPlayRequestStarted = true
            if reusingPreviousIdentity {
                emitLog("沿用上次端点（#\(identityRotation)）：先发 0x4303 清场旧会话（最多等 2.5s）…")
                requestSessionStop(timeout: 2.5, repeats: true) { [weak self] acked in
                    guard let self, self.active else { return }
                    if acked {
                        CarPlayRecoveryLedger.markCleanStop()
                        self.emitLog("旧会话已确认结束（0x4304），立即发起新 CarPlay")
                    }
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
        guard !requested, attemptIndex < plans.count else { return }
        reusingPreviousIdentity = false
        let plan = plans[attemptIndex]
        try requestSession(configuration)
        if expectsLocalControl {
            let run = generation
            for delay in [2.0, 4.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                    do { try self.requestSession(configuration) }
                    catch { self.finish("会话重试失败：\(error.localizedDescription)") }
                }
            }
        }
        requested = true
        stage("已请求在 \(plan.address):\(configuration.port) 启动 CarPlay（身份 #\(identityRotation)），等待 iPhone 控制连接")
    }
}
