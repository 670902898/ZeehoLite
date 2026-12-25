import CoreBluetooth
import Foundation

/// AE3 Pro 双蓝牙（ZEEHOK1 T-Box / ZEEHOK2 HMI）及 CFMOTO 系列原车 BLE 管理器
@MainActor
final class BLEVehicleManager: NSObject, ObservableObject {
    static let shared = BLEVehicleManager()

    nonisolated static let serviceUUID = CBUUID(string: "0000B354-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    nonisolated static let writeUUID = CBUUID(string: "0000B356-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    nonisolated static let notifyUUID = CBUUID(string: "0000B357-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    nonisolated static let hidServiceUUID = CBUUID(string: "1812")
    nonisolated static let fff0ServiceUUID = CBUUID(string: "FFF0")

    struct CandidateDevice: Identifiable, Equatable {
        let id: UUID
        let name: String
        var rssi: Int
        var hasB354: Bool
        var hasFFF0: Bool
        var hasHID: Bool

        var roleBadge: String {
            let upper = name.uppercased()
            if upper.hasPrefix("ZEEHOK1") { return "BLE1 · T-Box" }
            if upper.hasPrefix("ZEEHOK2") { return "BLE2 · HMI" }
            return hasFFF0 ? "双通道" : "AE3 Pro"
        }
    }

    enum Phase: String {
        case idle = "未连接"
        case scanning = "扫描中"
        case connecting = "正在连接"
        case discovering = "发现特征"
        case authenticating = "蓝牙认证中 (0x5A→0x5D)"
        case authenticated = "已认证"
        case bindingKey = "登记钥匙 (0x77)"
        case switchingHID = "切换 HID (0x78)"
        case syncingCloud = "云端备案"
        case ready = "就绪 · 遥测中"
        case failed = "异常"
    }

    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var statusMessage: String = "等待扫描车机蓝牙（ZEEHOK1 / ZEEHOK2 / CFMOTO）"
    @Published private(set) var isScanning = false
    @Published private(set) var candidates: [CandidateDevice] = []
    @Published private(set) var connectedDevice: CandidateDevice?
    @Published private(set) var isAuthenticated = false
    @Published private(set) var keyBoundOnBike = false
    @Published private(set) var cloudSynced = false
    @Published private(set) var hidNotice: String?
    @Published private(set) var lastFailureMessage: String?
    @Published private(set) var telemetry = BikeFrameCodec.TelemetryReading()
    @Published private(set) var rxFrameCount = 0

    /// 手动覆盖认证材料（可选，平时自动从当前选中车辆的 vehicleHomePage 获取）
    @Published var overrideEncryptValue: String = ""
    @Published var overrideAesKey: String = ""

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?

    private let parser = BikeFrameCodec.StreamParser()
    private var activeVin: String = ""
    private var activeEncryptValue: String = ""
    private var activeAesKey: String = ""
    private var activeIsGen3: Bool = true
    private var pendingBindFlow = false
    private var hidTimeoutTask: Task<Void, Never>?

    private let phoneIdKey = "zeeholite.ble.phoneIdentity.v1"

    private override init() {
        super.init()
    }

    /// 8 字节确定性本机身份（用于 0x77 登记与云端 airLock/save）
    var phoneIdentityBytes: Data {
        if let saved = UserDefaults.standard.string(forKey: phoneIdKey),
           let data = Data(hexString: saved), data.count == 8 {
            return data
        }
        var bytes = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 { bytes[i] = UInt8.random(in: 0...255) }
        let data = Data(bytes)
        UserDefaults.standard.set(data.hexString, forKey: phoneIdKey)
        return data
    }

    private func ensureCentral() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    func updateVehicleCredentials(vehicle: Vehicle?) {
        guard let vehicle else { return }
        activeVin = vehicle.vinNo
        let enc = overrideEncryptValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = overrideAesKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !enc.isEmpty {
            activeEncryptValue = enc
        } else if let vEnc = vehicle.bleEncryptValue, !vEnc.isEmpty {
            activeEncryptValue = vEnc
        }
        if !key.isEmpty {
            activeAesKey = key
        } else if let vKey = vehicle.bleAesKey, !vKey.isEmpty {
            activeAesKey = vKey
        }
        activeIsGen3 = vehicle.inductiveUnlock3Flag
        if !activeEncryptValue.isEmpty, !activeAesKey.isEmpty {
            DiagnosticsStore.log("BLE", "已加载云端认证材料（encryptValue=\(activeEncryptValue.count)字符, key=\(activeAesKey.count)字符, gen3=\(activeIsGen3)）", level: .ok)
        } else {
            DiagnosticsStore.log("BLE", "当前车辆暂未解析到 encryptInfo（encryptValue=\(activeEncryptValue.count), key=\(activeAesKey.count)）", level: .warn)
        }
    }

    func startScan(includeAll: Bool = false) {
        ensureCentral()
        candidates.removeAll()
        peripherals.removeAll()
        guard let central else { return }
        if central.state != .poweredOn {
            statusMessage = "请先在系统设置中开启蓝牙并授予权限"
            return
        }
        isScanning = true
        phase = .scanning
        statusMessage = "正在扫描 AE3 Pro 双蓝牙（ZEEHOK1 / ZEEHOK2）…"
        let services: [CBUUID]? = includeAll ? nil : nil // 全量扫描按名称与服务过滤，避免漏掉仅广播 HID 的 AE3 Pro
        central.scanForPeripherals(withServices: services, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        DiagnosticsStore.log("BLE", "开始扫描极核车机蓝牙")

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, self.isScanning else { return }
            self.stopScan()
        }
    }

    func stopScan() {
        central?.stopScan()
        isScanning = false
        if phase == .scanning {
            phase = connectedDevice == nil ? .idle : phase
            statusMessage = candidates.isEmpty ? "未发现极核车机，请靠近车辆并唤醒仪表" : "已发现 \(candidates.count) 个车机候选设备"
        }
    }

    func connect(device: CandidateDevice, vehicle: Vehicle?) {
        updateVehicleCredentials(vehicle: vehicle)
        stopScan()
        disconnect(resetStatus: false)
        guard let peripheral = peripherals[device.id], let central else {
            statusMessage = "设备对象已失效，请重新扫描"
            return
        }
        connectedDevice = device
        activePeripheral = peripheral
        peripheral.delegate = self
        phase = .connecting
        statusMessage = "正在连接 \(device.name)（\(device.roleBadge)）…"
        DiagnosticsStore.log("BLE", "连接车机：\(device.name) [\(device.roleBadge)]")
        central.connect(peripheral, options: nil)
    }

    func disconnect(resetStatus: Bool = true) {
        hidTimeoutTask?.cancel()
        hidTimeoutTask = nil
        pendingBindFlow = false
        if let p = activePeripheral {
            central?.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        writeChar = nil
        notifyChar = nil
        connectedDevice = nil
        isAuthenticated = false
        parser.clear()
        if resetStatus {
            phase = .idle
            statusMessage = "已断开车机蓝牙"
        }
    }

    /// 发起 0x5A → 0x5B → 0x5C → 0x5D 认证握手
    func startAuthentication(vehicle: Vehicle?) {
        updateVehicleCredentials(vehicle: vehicle)
        guard let writeChar, activePeripheral != nil else {
            statusMessage = "请先连接车机蓝牙并等待特征就绪"
            return
        }
        guard !activeEncryptValue.isEmpty, !activeAesKey.isEmpty else {
            phase = .failed
            statusMessage = "缺少云端认证材料（encryptValue / key），请先刷新车辆首页或手动填写"
            DiagnosticsStore.log("BLE", "缺少认证材料 encryptValue/key", level: .warn)
            return
        }

        isAuthenticated = false
        lastFailureMessage = nil
        phase = .authenticating
        statusMessage = "发送 0x5A 认证起始帧…"

        // 关键修复：云端 encryptInfo.encryptValue 是 128 字符十六进制串，需解码为 64 字节原始二进制发送
        let cleanEnc = activeEncryptValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawEncrypt = Data(hexString: cleanEnc) ?? Data(cleanEnc.utf8)
        let pb = BikeFrameCodec.encodeBytesField(number: 1, value: rawEncrypt)
        let frame = BikeFrameCodec.encode(command: BikeFrameCodec.Cmd.authStart, payload: pb)
        sendFrame(frame, to: writeChar)
        DiagnosticsStore.log("BLE", "TX 0x5A (rawEncrypt=\(rawEncrypt.count)B, frame=\(frame.count)B)")
    }

    /// 一键执行蓝牙钥匙登记（0x77 → 0xF7 → 可选 0x78 → 云端 airLock/save）
    func startKeyBindingFlow(vehicle: Vehicle?) {
        updateVehicleCredentials(vehicle: vehicle)
        pendingBindFlow = true
        if !isAuthenticated {
            startAuthentication(vehicle: vehicle)
            return
        }
        sendBindKey0x77()
    }

    /// 请求开启车机实时遥测流（0x7C → 0xFC / 0xFD）
    func startTelemetryStream() {
        guard let writeChar, isAuthenticated else { return }
        let frame = BikeFrameCodec.encode(command: BikeFrameCodec.Cmd.telemetryStart, payload: Data())
        sendFrame(frame, to: writeChar)
        DiagnosticsStore.log("BLE", "TX 0x7C 请求开启实时遥测")
    }

    private func sendBindKey0x77() {
        guard let writeChar else { return }
        phase = .bindingKey
        statusMessage = "正在写入本机身份到车机 (0x77)…"
        let pb = BikeFrameCodec.encodeBytesField(number: 1, value: phoneIdentityBytes)
        let frame = BikeFrameCodec.encode(command: BikeFrameCodec.Cmd.bindKey, payload: pb)
        sendFrame(frame, to: writeChar)
        DiagnosticsStore.log("BLE", "TX 0x77 phoneId=\(phoneIdentityBytes.hexString)")
    }

    private func sendSwitchHID0x78() {
        guard let writeChar else { return }
        phase = .switchingHID
        statusMessage = "发送 HID 广播切换 (0x78)，AE3 Pro 若无回包将自动放行…"
        let pb = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
        let frame = BikeFrameCodec.encode(command: BikeFrameCodec.Cmd.switchHID, payload: pb)
        sendFrame(frame, to: writeChar)
        DiagnosticsStore.log("BLE", "TX 0x78 (broadcast_type=2)")

        hidTimeoutTask?.cancel()
        hidTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.phase == .switchingHID else { return }
            self.hidNotice = "车机未回复 0xF8（AE3 Pro 默认已广播 0x1812 HID），已自动放行并继续云端备案"
            DiagnosticsStore.log("BLE", "0x78 5s 无回包，AE3 Pro 兼容策略自动放行", level: .warn)
            await self.finishCloudBackup()
        }
    }

    private func finishCloudBackup() async {
        pendingBindFlow = false
        guard !activeVin.isEmpty else {
            phase = .ready
            statusMessage = "车机登记已完成（未登录或无 VIN，已跳过云端白名单备案）"
            startTelemetryStream()
            return
        }
        phase = .syncingCloud
        statusMessage = "正在同步云端钥匙白名单 (type=\(activeIsGen3 ? "3.0" : "2.0"))…"
        do {
            try await ZeehoAPIClient.shared.registerBluetoothKeyCloud(
                vin: activeVin,
                phoneIdentityHex: phoneIdentityBytes.hexString,
                isGen3: activeIsGen3
            )
            cloudSynced = true
            lastFailureMessage = nil
            phase = .ready
            statusMessage = "蓝牙钥匙登记与云端 3.0 备案均已完成！"
        } catch {
            phase = .ready
            lastFailureMessage = "云端备案失败：\(error.localizedDescription)"
            statusMessage = "车机本地登记已完成（云端备案失败：\(error.localizedDescription)）"
            DiagnosticsStore.log("BLE", "云端备案失败：\(error.localizedDescription)", level: .warn)
        }
        startTelemetryStream()
    }

    private func sendFrame(_ data: Data, to char: CBCharacteristic) {
        guard let p = activePeripheral else { return }
        let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(data, for: char, type: writeType)
    }

    private func handleFrame(_ frame: BikeFrameCodec.Frame) {
        rxFrameCount += 1
        switch frame.command {
        case BikeFrameCodec.Cmd.authChallenge:
            DiagnosticsStore.log("BLE", "RX 0x5B 收到挑战帧 (\(frame.payload.count)B)")
            guard let pin = BikeFrameCodec.solveChallenge(payload: frame.payload, aesKeyText: activeAesKey) else {
                phase = .failed
                statusMessage = "0x5B 挑战解密失败，请核对云端 AES Key 是否匹配"
                DiagnosticsStore.log("BLE", "0x5B AES-256-ECB 解密失败", level: .error)
                return
            }
            let pb = BikeFrameCodec.encodeBytesField(number: 1, value: pin)
            let resp = BikeFrameCodec.encode(command: BikeFrameCodec.Cmd.authResponse, payload: pb)
            if let writeChar {
                sendFrame(resp, to: writeChar)
                DiagnosticsStore.log("BLE", "TX 0x5C 已回复解密 PIN (\(pin.count)B)")
            }

        case BikeFrameCodec.Cmd.authResult:
            let code = BikeFrameCodec.parseAuthResult(payload: frame.payload)
            DiagnosticsStore.log("BLE", "RX 0x5D payload=\(frame.payload.hexString.isEmpty ? "<empty/proto3_0>" : frame.payload.hexString) → code=\(code)")
            if code == 0 {
                isAuthenticated = true
                phase = .authenticated
                statusMessage = "蓝牙握手认证通过（0x5D = 0）"
                DiagnosticsStore.log("BLE", "车机蓝牙认证通过！", level: .ok)
                if pendingBindFlow {
                    sendBindKey0x77()
                } else {
                    startTelemetryStream()
                }
            } else {
                isAuthenticated = false
                pendingBindFlow = false
                phase = .failed
                lastFailureMessage = "认证被拒（0x5D field1 = \(code)）"
                statusMessage = "认证被车机拒绝（0x5D field1 = \(code)），请尝试切换到另一路蓝牙（BLE1/BLE2）或刷新云端密钥"
                DiagnosticsStore.log("BLE", "认证被拒 code=\(code)", level: .error)
            }

        case BikeFrameCodec.Cmd.bindKeyAck:
            keyBoundOnBike = true
            DiagnosticsStore.log("BLE", "RX 0xF7 车机本地登记成功", level: .ok)
            sendSwitchHID0x78()

        case BikeFrameCodec.Cmd.switchHIDAck:
            hidTimeoutTask?.cancel()
            hidTimeoutTask = nil
            let ackCode = BikeFrameCodec.parseAuthResult(payload: frame.payload)
            hidNotice = ackCode == 0 ? "HID 广播切换成功（0xF8 = 0）" : "车机回复 0xF8 = \(ackCode)，已继续云端备案"
            DiagnosticsStore.log("BLE", "RX 0xF8 code=\(ackCode)")
            Task { await self.finishCloudBackup() }

        case BikeFrameCodec.Cmd.telemetryAck:
            phase = .ready
            statusMessage = "实时遥测通道已开启"
            DiagnosticsStore.log("BLE", "RX 0xFC 实时遥测确认", level: .ok)

        case BikeFrameCodec.Cmd.periodicTelemetry, BikeFrameCodec.Cmd.dashTelemetry:
            telemetry = BikeFrameCodec.parseTelemetry(frame: frame, existing: telemetry)
            if phase != .ready { phase = .ready }

        default:
            DiagnosticsStore.log("BLE", String(format: "RX 未知命令 0x%02X (%dB)", frame.command, frame.payload.count))
        }
    }
}

extension BLEVehicleManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.bluetoothState = central.state
            if central.state != .poweredOn {
                self.isScanning = false
                self.statusMessage = "蓝牙未开启或未授权（状态：\(central.state.rawValue)）"
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let upper = name.uppercased()
        let hasB354 = services.contains(Self.serviceUUID) || services.contains(CBUUID(string: "B354"))
        let isZeehoBike = upper.hasPrefix("ZEEHOK") || hasB354
        guard isZeehoBike else { return }

        let hasFFF0 = services.contains(Self.fff0ServiceUUID)
        let hasHID = services.contains(Self.hidServiceUUID)
        let rssiVal = RSSI.intValue == 127 ? -99 : RSSI.intValue

        Task { @MainActor in
            self.peripherals[peripheral.identifier] = peripheral
            let item = CandidateDevice(
                id: peripheral.identifier,
                name: name.isEmpty ? "ZEEHO-\(peripheral.identifier.uuidString.prefix(6))" : name,
                rssi: rssiVal,
                hasB354: hasB354,
                hasFFF0: hasFFF0,
                hasHID: hasHID
            )
            if let idx = self.candidates.firstIndex(where: { $0.id == item.id }) {
                self.candidates[idx] = item
            } else {
                self.candidates.append(item)
                DiagnosticsStore.log("BLE", "发现候选车机：\(item.name) [\(item.roleBadge)] RSSI=\(item.rssi)")
            }
            self.candidates.sort { $0.rssi > $1.rssi }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.phase = .discovering
            self.statusMessage = "已连接 \(peripheral.name ?? "车机")，正在发现 B354 服务…"
            DiagnosticsStore.log("BLE", "物理链路已连接：\(peripheral.name ?? peripheral.identifier.uuidString)", level: .ok)
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.phase = .failed
            self.statusMessage = "连接失败：\(error?.localizedDescription ?? "未知错误")"
            DiagnosticsStore.log("BLE", "连接车机失败：\(error?.localizedDescription ?? "unknown")", level: .error)
            self.connectedDevice = nil
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.hidTimeoutTask?.cancel()
            self.isAuthenticated = false
            self.writeChar = nil
            self.notifyChar = nil
            self.connectedDevice = nil
            self.phase = .idle
            self.statusMessage = error == nil ? "车机蓝牙已断开" : "车机连接中断：\(error!.localizedDescription)"
            DiagnosticsStore.log("BLE", self.statusMessage, level: error == nil ? .info : .warn)
        }
    }
}

extension BLEVehicleManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let error {
                self.phase = .failed
                self.statusMessage = "发现服务失败：\(error.localizedDescription)"
                return
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
                self.phase = .failed
                self.statusMessage = "未找到极核 B354 认证服务，请尝试切换另一路蓝牙"
                return
            }
            peripheral.discoverCharacteristics([Self.writeUUID, Self.notifyUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            if let error {
                self.phase = .failed
                self.statusMessage = "发现特征失败：\(error.localizedDescription)"
                return
            }
            for ch in service.characteristics ?? [] {
                if ch.uuid == Self.writeUUID { self.writeChar = ch }
                if ch.uuid == Self.notifyUUID { self.notifyChar = ch }
            }
            guard let notifyChar = self.notifyChar, self.writeChar != nil else {
                self.phase = .failed
                self.statusMessage = "缺少 B356/B357 读写特征"
                return
            }
            peripheral.setNotifyValue(true, for: notifyChar)
            DiagnosticsStore.log("BLE", "已订阅 B357 通知特征", level: .ok)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if let error {
                self.phase = .failed
                self.statusMessage = "订阅通知失败：\(error.localizedDescription)"
                return
            }
            if characteristic.isNotifying {
                self.statusMessage = "通道就绪，准备发起认证…"
                if !self.activeEncryptValue.isEmpty, !self.activeAesKey.isEmpty {
                    self.startAuthentication(vehicle: nil)
                } else {
                    DiagnosticsStore.log("BLE", "通道已就绪但缺少云端 encryptInfo，尝试在线拉取 vehicleHomePage…", level: .warn)
                    Task {
                        if !self.activeVin.isEmpty,
                           let detail = try? await ZeehoAPIClient.shared.fetchVehicleDetail(vin: self.activeVin) {
                            self.updateVehicleCredentials(vehicle: detail)
                        }
                        if !self.activeEncryptValue.isEmpty, !self.activeAesKey.isEmpty {
                            self.startAuthentication(vehicle: nil)
                        } else {
                            self.phase = .failed
                            self.lastFailureMessage = "云端未返回 encryptInfo，请回到车辆页下拉刷新后再连蓝牙"
                            self.statusMessage = self.lastFailureMessage ?? ""
                            DiagnosticsStore.log("BLE", "在线补拉 encryptInfo 仍为空，中止 0x5A", level: .error)
                        }
                    }
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value, !value.isEmpty else { return }
        Task { @MainActor in
            let frames = self.parser.feed(value)
            for frame in frames {
                self.handleFrame(frame)
            }
        }
    }
}
