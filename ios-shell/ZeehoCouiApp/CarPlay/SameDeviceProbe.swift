import Foundation

/// 跨启动 CarPlay 会话恢复台账：仅在真正建立过 CarPlay 控制会话（didVerifyControl）后才记录，
/// 避免单次启动失败把后续首连锁在无意义的清场循环里。
private struct CarPlayRecoveryLedger {
    private static let prefix = "zeeho.carplay.recovery."

    var wasLive: Bool
    var lastDeviceID: String

    static func load() -> CarPlayRecoveryLedger {
        let d = UserDefaults.standard
        return CarPlayRecoveryLedger(
            wasLive: d.bool(forKey: prefix + "wasLive"),
            lastDeviceID: d.string(forKey: prefix + "lastDeviceID") ?? ""
        )
    }

    func save() {
        let d = UserDefaults.standard
        d.set(wasLive, forKey: Self.prefix + "wasLive")
        d.set(lastDeviceID, forKey: Self.prefix + "lastDeviceID")
    }

    static func markHealthy(deviceID: String) {
        CarPlayRecoveryLedger(wasLive: true, lastDeviceID: deviceID).save()
    }

    static func markCleanStop() {
        CarPlayRecoveryLedger(wasLive: false, lastDeviceID: "").save()
    }
}

/// 主线程运行的本机 iAP2 虚拟配件探针（严格对齐原版 CarWithin 主队列 RunLoop 调度）：
/// - CoreAccessories (`ACCTransportClient`) 必须在主线程创建端点并回调，避免后台队列 XPC 静默丢弃；
/// - 优先按「真实局域网 IP + Wi-Fi 组 → 真实局域网 IP（无 Wi-Fi 组）→ 127.0.0.1 回环(T2) → 127.0.0.1 虚拟(T8)」顺序自动尝试；
/// - 每轮给予充足系统协商窗口（20~24s），兼容首次弹出系统 CarPlay 权限确认框。
final class SameDeviceProbe {
    private struct AttemptPlan {
        let transportType: UInt
        let address: String
        let includeWifiTLV: Bool
        let label: String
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
    private var controlVerified = false
    private var receivedVideo = false
    private var expectsLocalControl = true

    private var plans: [AttemptPlan] = []
    private var attemptIndex = 0
    private var activeDeviceID = ""
    private var activeName = ""
    private var needsStaleCleanup = false
    private var stopToken: UUID?
    private var stopAckHandler: (() -> Void)?

    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?

    deinit { transport.stop() }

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
            guard self.active, self.linked || self.requested || self.controlVerified else {
                self.stopOnMain()
                return
            }
            self.requestSessionStop(timeout: 1.8) { [weak self] acked in
                guard let self else { return }
                if acked {
                    CarPlayRecoveryLedger.markCleanStop()
                    self.emitLog("系统已确认 CarPlay 会话结束（0x4304）")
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

    func didVerifyControl() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active, !self.controlVerified else { return }
            self.controlVerified = true
            CarPlayRecoveryLedger.markHealthy(deviceID: self.activeDeviceID)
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
        self.activeName = configuration.name
        self.attemptIndex = 0

        let ledger = CarPlayRecoveryLedger.load()
        self.needsStaleCleanup = ledger.wasLive && ledger.lastDeviceID == configuration.deviceID

        self.plans = Self.buildPlans(configuration: configuration, expectsLocalControl: expectsLocalControl)
        emitLog("本机 CoreAccessories 环境：\(DirectAccessoryTransport.environmentSummary())")
        emitLog("CarPlay 握手计划共 \(plans.count) 轮，优先路径：\(plans.first?.label ?? "默认")")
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
                timeoutSeconds: 30.0
            )]
        }

        var list: [AttemptPlan] = []
        if hasRealWifi && hasValidWifi {
            // 第 1 轮：严格对齐原版 CarWithin 实测成功路径（T2 + 真实 Wi-Fi IP + Wi-Fi 凭证组）
            list.append(AttemptPlan(
                transportType: 2,
                address: configuration.address,
                includeWifiTLV: true,
                label: "T2·\(configuration.address)+WiFi(\(cleanSsid))",
                timeoutSeconds: 22.0
            ))
            // 第 2 轮：真实 Wi-Fi IP 但省略 Wi-Fi 组（防止 2.4G 车机热点被 5GHz 信道字段干扰）
            list.append(AttemptPlan(
                transportType: 2,
                address: configuration.address,
                includeWifiTLV: false,
                label: "T2·\(configuration.address)·无WiFi组",
                timeoutSeconds: 18.0
            ))
        } else if hasRealWifi {
            list.append(AttemptPlan(
                transportType: 2,
                address: configuration.address,
                includeWifiTLV: false,
                label: "T2·\(configuration.address)",
                timeoutSeconds: 22.0
            ))
        }
        // 回环路径：不依赖外部 Wi-Fi 热点也可在本机拉起 CarPlay 预览与触控
        list.append(AttemptPlan(
            transportType: 2,
            address: "127.0.0.1",
            includeWifiTLV: false,
            label: "T2·127.0.0.1回环",
            timeoutSeconds: 16.0
        ))
        list.append(AttemptPlan(
            transportType: 8,
            address: "127.0.0.1",
            includeWifiTLV: false,
            label: "T8·127.0.0.1虚拟通道",
            timeoutSeconds: 14.0
        ))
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
        controlVerified = false
        receivedVideo = false
        milestone = nil
        stopToken = nil
        stopAckHandler = nil

        // 第 1 轮沿用稳定 deviceID（避免每次都弹出新 CarPlay 配件授权），失败重试再轮换尾字节清场
        activeDeviceID = Self.rotatedDeviceID(configuration.deviceID, rotation: attemptIndex)

        transport.onData = { [weak self] data in
            self?.receive(data)
        }
        do {
            try transport.start(withIdentifier: activeDeviceID, transportType: plan.transportType)
            stage("已创建本机配件端点（第 \(attemptIndex + 1)/\(plans.count) 轮 · \(plan.label)），等待 iOS 响应 iAP2")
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
            // 若 6 秒内连最基础的 iAP2 SYN 都没回应，说明当前传输通道未被系统响应，快速切换下一轮
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.linked, !self.controlVerified else { return }
                self.emitLog("第 \(self.attemptIndex + 1) 轮（\(plan.label)）6 秒无 iAP2 链路应答，切换通道重试")
                self.handleControlTimeout(run)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + plan.timeoutSeconds) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.controlVerified else { return }
                self.handleControlTimeout(run)
            }
        } catch {
            finish("本机配件传输失败：\(error.localizedDescription)")
        }
    }

    private func handleControlTimeout(_ run: UUID) {
        guard active, generation == run, expectsLocalControl, !controlVerified else { return }
        emitLog("第 \(attemptIndex + 1)/\(plans.count) 轮超时（链路=\(linked ? "通" : "无")，认证=\(authenticated ? "通" : "无")，识别=\(identified ? "通" : "无")，0x4301=\(requested ? "已发" : "未发")）")
        guard attemptIndex + 1 < plans.count else {
            if !linked {
                finish("iOS 未响应本机 iAP2 虚拟配件（\(plans.count) 轮均无链路应答）。请在系统设置确认「通用 → CarPlay 车载」与「屏幕使用时间 → 内容和隐私访问限制」未禁用 CarPlay；若当前签名限制了私有 CoreAccessories XPC，可切用「手机镜像」或「投屏导航」。")
            } else {
                finish("CarPlay 控制连接未建立（链路=通，认证=\(authenticated ? "通" : "无")，识别=\(identified ? "通" : "无")，0x4301=\(requested ? "已发" : "未发")）。请确认已连接 Wi-Fi 且未禁用本地网络权限后重试。")
            }
            return
        }
        attemptIndex += 1
        stage("正在切换通道重试 CarPlay（第 \(attemptIndex + 1)/\(plans.count) 轮）…")
        requestSessionStop(timeout: 1.2) { [weak self] _ in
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
        controlVerified = false
        receivedVideo = false
        milestone = nil
        stopToken = nil
        stopAckHandler = nil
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
        let delta = UInt8(((rotation - 1) % 3) + 1)
        parts[5] = String(format: "%02X", tail ^ delta)
        return parts.joined(separator: ":")
    }

    private func emitLog(_ message: String) {
        onLog?(message)
    }

    private func stage(_ message: String) {
        onLog?(message)
        onStage?(message)
    }

    private func finish(_ message: String) {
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
            if needsStaleCleanup && attemptIndex == 0 {
                needsStaleCleanup = false
                emitLog("检测到上次异常退出，先发 0x4303 清场旧会话…")
                requestSessionStop(timeout: 1.5) { [weak self] acked in
                    guard let self, self.active else { return }
                    if acked { CarPlayRecoveryLedger.markCleanStop() }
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
        let plan = plans[attemptIndex]
        try requestSession(configuration)
        if expectsLocalControl {
            let run = generation
            for delay in [2.5, 5.5, 9.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.active, self.generation == run, !self.controlVerified else { return }
                    do { try self.requestSession(configuration) }
                    catch { self.finish("会话重试失败：\(error.localizedDescription)") }
                }
            }
        }
        requested = true
        stage("已请求在 \(plan.address):\(configuration.port) 启动 CarPlay，等待 iPhone 控制连接")
    }
}
