import CoreBluetooth
import CoreLocation
import Foundation
import UIKit

/// 极核车机 BLE 私有帧协议编解码器（AB CD <cmd:u8> <len:u16le> <payload> <sum8> CF）
enum BikeFrameCodec {
    static let magic: [UInt8] = [0xAB, 0xCD]
    static let tail: UInt8 = 0xCF
    static let maxPayload = 244

    enum Cmd {
        static let authStart: UInt8 = 0x5A
        static let authChallenge: UInt8 = 0x5B
        static let authResponse: UInt8 = 0x5C
        static let authResult: UInt8 = 0x5D
        static let openVirtualGauge: UInt8 = 0x72
        static let bindKey: UInt8 = 0x77
        static let switchHID: UInt8 = 0x78
        static let telemetryStart: UInt8 = 0x7C
        static let pairStatusQuery: UInt8 = 0x7F
        static let customAudioChunk: UInt8 = 0x13

        static let customAudioAck: UInt8 = 0x93
        static let defaultAck: UInt8 = 0xF2
        static let dashTelemetry: UInt8 = 0xF3
        static let bindKeyAck: UInt8 = 0xF7
        static let switchHIDAck: UInt8 = 0xF8
        static let telemetryAck: UInt8 = 0xFC
        static let periodicTelemetry: UInt8 = 0xFD
        static let pairStatusAck: UInt8 = 0xFF
    }

    struct Frame: Equatable {
        let command: UInt8
        let payload: Data
        let raw: Data
    }

    struct ProtoField: Equatable {
        let number: Int
        let wireType: Int
        let varint: UInt64
        let bytes: Data
    }

    struct TelemetryReading: Equatable {
        var headLockState: Int?
        var socPercent: Double?
        var voltageV: Double?
        var tempC: Double?
        var speedKph: Int = 0
        var powerWatts: Int = 0
        var odometerRaw: Int?
        var gearMode: Int = 1
        var readyFlag: Bool = false
        var lastCommand: UInt8 = 0
        var updatedAt: Date = Date()
    }

    static func checksum(command: UInt8, payload: Data) -> UInt8 {
        let len = payload.count
        var sum = Int(command) + (len & 0xFF) + ((len >> 8) & 0xFF)
        for byte in payload { sum += Int(byte) }
        return UInt8(sum & 0xFF)
    }

    static func encode(command: UInt8, payload: Data = Data()) -> Data {
        var out = Data(magic)
        out.append(command)
        out.append(UInt8(payload.count & 0xFF))
        out.append(UInt8((payload.count >> 8) & 0xFF))
        out.append(payload)
        out.append(checksum(command: command, payload: payload))
        out.append(tail)
        return out
    }

    final class StreamParser {
        private var buffer = Data()
        private let maxBuffer = 2048

        func clear() { buffer.removeAll() }

        func feed(_ chunk: Data) -> [Frame] {
            buffer.append(chunk)
            if buffer.count > maxBuffer {
                buffer.removeFirst(buffer.count - maxBuffer)
            }
            var frames: [Frame] = []
            while buffer.count >= 2 {
                if buffer[buffer.startIndex] != 0xAB { buffer.removeFirst(); continue }
                if buffer[buffer.startIndex + 1] != 0xCD { buffer.removeFirst(); continue }
                if buffer.count < 5 { break }
                let cmd = buffer[buffer.startIndex + 2]
                let len = Int(buffer[buffer.startIndex + 3]) | (Int(buffer[buffer.startIndex + 4]) << 8)
                if len > BikeFrameCodec.maxPayload { buffer.removeFirst(); continue }
                let total = 5 + len + 2
                if buffer.count < total { break }
                let payload = Data(buffer[(buffer.startIndex + 5)..<(buffer.startIndex + 5 + len)])
                let gotSum = buffer[buffer.startIndex + 5 + len]
                let gotTail = buffer[buffer.startIndex + 5 + len + 1]
                if gotSum == BikeFrameCodec.checksum(command: cmd, payload: payload) && gotTail == BikeFrameCodec.tail {
                    let raw = Data(buffer[buffer.startIndex..<(buffer.startIndex + total)])
                    frames.append(Frame(command: cmd, payload: payload, raw: raw))
                    buffer.removeFirst(total)
                } else {
                    buffer.removeFirst()
                }
            }
            return frames
        }
    }

    static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    static func encodeBytesField(number: Int, value: Data) -> Data {
        encodeVarint(UInt64((number << 3) | 2)) + encodeVarint(UInt64(value.count)) + value
    }

    static func encodeVarintField(number: Int, value: UInt64) -> Data {
        encodeVarint(UInt64((number << 3) | 0)) + encodeVarint(value)
    }

    static func decodeFields(_ payload: Data) -> [ProtoField] {
        var result: [ProtoField] = []
        var offset = payload.startIndex

        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard offset < payload.endIndex else { return nil }
                let byte = payload[offset]
                offset += 1
                value |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 { return value }
            }
            return nil
        }

        while offset < payload.endIndex {
            guard let tag = readVarint(), tag > 0 else { break }
            let number = Int(tag >> 3)
            let wire = Int(tag & 0x07)
            switch wire {
            case 0:
                guard let v = readVarint() else { return result }
                result.append(ProtoField(number: number, wireType: 0, varint: v, bytes: Data()))
            case 1:
                guard offset + 8 <= payload.endIndex else { return result }
                let b = Data(payload[offset..<(offset + 8)])
                offset += 8
                let bits = b.enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
                result.append(ProtoField(number: number, wireType: 1, varint: bits, bytes: b))
            case 2:
                guard let len = readVarint(), len <= 512, offset + Int(len) <= payload.endIndex else { return result }
                let b = Data(payload[offset..<(offset + Int(len))])
                offset += Int(len)
                result.append(ProtoField(number: number, wireType: 2, varint: len, bytes: b))
            case 5:
                guard offset + 4 <= payload.endIndex else { return result }
                let b = Data(payload[offset..<(offset + 4)])
                offset += 4
                let bits = b.enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
                result.append(ProtoField(number: number, wireType: 5, varint: bits, bytes: b))
            default:
                return result
            }
        }
        return result
    }

    static func solveChallenge(payload: Data, aesKeyText: String) -> Data? {
        let fields = decodeFields(payload)
        guard let challengeField = fields.first(where: { $0.number == 1 && $0.wireType == 2 }) else { return nil }
        let cipherData: Data
        if let hexStr = String(data: challengeField.bytes, encoding: .utf8),
           let decoded = Data(hexString: hexStr), !decoded.isEmpty, decoded.count % 16 == 0 {
            cipherData = decoded
        } else if challengeField.bytes.count % 16 == 0 {
            cipherData = challengeField.bytes
        } else {
            return nil
        }
        return GatewaySigner.aesECBDecrypt(cipherData: cipherData, keyData: Data(aesKeyText.utf8))
    }

    /// Proto3 默认省略 0，空载荷 `{}` 代表成功 0！
    static func parseResultVarint(payload: Data) -> Int64 {
        if payload.isEmpty { return 0 }
        let fields = decodeFields(payload)
        guard let f1 = fields.first(where: { $0.number == 1 && $0.wireType == 0 }) else { return 0 }
        return Int64(bitPattern: f1.varint)
    }

    static func parseTelemetry(frame: Frame, existing: TelemetryReading) -> TelemetryReading {
        var reading = existing
        reading.lastCommand = frame.command
        reading.updatedAt = Date()
        let fields = decodeFields(frame.payload)

        if frame.command == Cmd.periodicTelemetry {
            for field in fields {
                switch field.number {
                case 1 where field.wireType == 0:
                    if field.varint <= 2 { reading.headLockState = Int(field.varint) }
                case 2 where field.wireType == 0:
                    if field.varint <= 200 { reading.socPercent = Double(field.varint) / 2.0 }
                case 5 where field.wireType == 5:
                    let v = Double(Float(bitPattern: UInt32(truncatingIfNeeded: field.varint)))
                    if v.isFinite, (0...200).contains(v) { reading.voltageV = v }
                case 6 where field.wireType == 5:
                    let t = Double(Float(bitPattern: UInt32(truncatingIfNeeded: field.varint)))
                    if t.isFinite, (-50...150).contains(t) { reading.tempC = t }
                default: break
                }
            }
        } else if frame.command == Cmd.dashTelemetry {
            var sawSpeed = false
            for field in fields where field.wireType == 0 {
                switch field.number {
                case 1:
                    if field.varint <= 300 { reading.speedKph = Int(field.varint); sawSpeed = true }
                case 2:
                    if field.varint <= 100_000 { reading.powerWatts = Int(field.varint) - 1500 }
                case 3:
                    reading.odometerRaw = Int(field.varint)
                case 4:
                    if field.varint <= 100 { reading.socPercent = Double(field.varint) }
                case 5:
                    if field.varint <= 10 { reading.gearMode = max(1, Int(field.varint)) }
                case 6:
                    reading.readyFlag = field.varint != 0
                default: break
                }
            }
            if !sawSpeed && !fields.isEmpty { reading.speedKph = 0 }
        }
        return reading
    }
}

extension Data {
    init?(hexString: String) {
        let clean = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
        var data = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        self = data
    }

    var hexString: String {
        map { String(format: "%02X", $0) }.joined()
    }
}

/// 蓝牙孪生仪表 GPS 速度源策略
enum GaugeGpsSpeedMode: String, CaseIterable, Codable, Identifiable {
    case off = "off"
    case above45 = "above_45"
    case always = "always"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "仅车机 BLE 表显速度"
        case .above45: return "45 km/h 以上自动切换 GPS 真实速度"
        case .always: return "全程优先 GPS 真实速度"
        }
    }
}

/// AE3 Pro 感应解锁 3.0 双蓝牙（ZEEHOK1 + ZEEHOK2 + 系统 0x1812 HID LTK 配对）& 蓝牙孪生仪表管理器
@MainActor
final class ZeehoBleVehicleManager: NSObject, ObservableObject {
    static let shared = ZeehoBleVehicleManager()

    nonisolated static let ble1ServiceUUID = CBUUID(string: "0000B354-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    nonisolated static let ble1WriteUUID = CBUUID(string: "0000B356-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    nonisolated static let ble1NotifyUUID = CBUUID(string: "0000B357-D6D8-C7EC-BDF0-EAB1BFC6BCBC")

    nonisolated static let ble2ServiceUUID = CBUUID(string: "0000B555-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    nonisolated static let ble2WriteUUID = CBUUID(string: "0000B557-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    nonisolated static let ble2NotifyUUID = CBUUID(string: "0000B558-D6D8-C7EC-BDF0-EAB1BFC6BCBC")

    nonisolated static let hidServiceUUID = CBUUID(string: "1812")
    nonisolated static let hidReportMapUUID = CBUUID(string: "2A4B")
    nonisolated static let hidInfoUUID = CBUUID(string: "2A4A")
    nonisolated static let hidReportUUID = CBUUID(string: "2A4D")
    nonisolated static let fff0ServiceUUID = CBUUID(string: "FFF0")

    struct CandidateBikePeripheral: Identifiable, Equatable {
        let id: UUID
        var name: String
        var rssi: Int
        var hasB354: Bool
        var hasB555: Bool
        var hasHID: Bool

        var isBle2Hmi: Bool {
            let u = name.uppercased()
            return u.hasPrefix("ZEEHOK2") || (hasB555 && !hasB354)
        }

        var roleBadge: String {
            let u = name.uppercased()
            if u.hasPrefix("ZEEHOK1") { return "BLE1 · T-Box 主控" }
            if u.hasPrefix("ZEEHOK2") { return "BLE2 · HMI 仪表" }
            if hasB354 { return "BLE1 · 车机认证" }
            if hasB555 { return "BLE2 · 仪表通道" }
            return "极核车机"
        }
    }

    struct InductivePairingProgress: Equatable {
        var isRunning: Bool = false
        var currentStep: Int = 0 // 0..6
        var stepTitle: String = "准备就绪"
        var detailText: String = "请靠近车辆并点亮仪表屏幕，完全退出官方极核 App 后台后点击「一键配对双蓝牙 3.0」。"
        var ble1Summary: String = "待配对"
        var ble2Summary: String = "待配对"
        var cloudSummary: String = "待备案"
        var succeeded: Bool = false
    }

    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var isScanning = false
    @Published private(set) var candidates: [CandidateBikePeripheral] = []
    @Published private(set) var isConnected = false
    @Published private(set) var isAuthenticated = false
    @Published private(set) var connectedName: String?
    @Published private(set) var statusMessage: String = "未连接车机蓝牙"
    @Published private(set) var telemetry = BikeFrameCodec.TelemetryReading()
    @Published private(set) var pairingProgress = InductivePairingProgress()
    @Published private(set) var isGaugeStreaming = false
    @Published private(set) var gpsSpeedKph: Double = 0
    @Published private(set) var audioTransferProgress: Double?

    @Published var gpsSpeedMode: GaugeGpsSpeedMode = {
        let raw = UserDefaults.standard.string(forKey: "zeehocoui.gauge.gps_mode.v1") ?? "above_45"
        return GaugeGpsSpeedMode(rawValue: raw) ?? .above45
    }() {
        didSet {
            UserDefaults.standard.set(gpsSpeedMode.rawValue, forKey: "zeehocoui.gauge.gps_mode.v1")
            updateGpsTrackingState()
        }
    }

    @Published var gaugeBoostThresholdW: Int = {
        let saved = UserDefaults.standard.integer(forKey: "zeehocoui.gauge.boost_threshold.v1")
        return saved > 500 ? saved : 3200
    }() {
        didSet {
            UserDefaults.standard.set(gaugeBoostThresholdW, forKey: "zeehocoui.gauge.boost_threshold.v1")
        }
    }

    /// 融合 BLE 表显速度与 GPS 真实速度的最终孪生仪表车速
    var effectiveGaugeSpeedKph: Int {
        let bleSpd = telemetry.speedKph
        switch gpsSpeedMode {
        case .off:
            return bleSpd
        case .above45:
            if (bleSpd >= 45 || gpsSpeedKph >= 45.0) && gpsSpeedKph > 1.0 {
                return Int(gpsSpeedKph.rounded())
            }
            return bleSpd
        case .always:
            return gpsSpeedKph > 0.8 ? Int(gpsSpeedKph.rounded()) : bleSpd
        }
    }

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var controlWriteChar: CBCharacteristic?
    private var controlNotifyChar: CBCharacteristic?
    private var discoveredServices: [CBService] = []
    private var hidCharacteristics: [CBCharacteristic] = []

    private let parser = BikeFrameCodec.StreamParser()
    private var locationManager: CLLocationManager?

    // 异步挂起续体（用于串联连接、服务发现、帧应答与系统 0x1812 HID 配对弹窗）
    private var connectContinuation: CheckedContinuation<Bool, Never>?
    private var serviceReadyContinuation: CheckedContinuation<Bool, Never>?
    private var awaitedCommand: UInt8?
    private var frameContinuation: CheckedContinuation<BikeFrameCodec.Frame?, Never>?
    private var hidBondContinuation: CheckedContinuation<(Bool, String), Never>?
    private var activeAesKey: String = ""

    private let phoneIdKey = "zeehocoui.inductive.phone_id.v1"
    private let savedBle1Prefix = "zeehocoui.gauge.peripheral.v1."
    private let savedBle2Prefix = "zeehocoui.ble2.peripheral.v1."

    private override init() {
        super.init()
    }

    /// 持久化的 8 字节本机身份（完全兼容旧版 zeehocoui.inductive.phone_id.v1，避免升级后车机已绑钥匙失效）
    var phoneIdentityBytes: Data {
        if let saved = UserDefaults.standard.string(forKey: phoneIdKey),
           let data = Data(hexString: saved), data.count == 8 {
            return data
        }
        var bytes = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 { bytes[i] = UInt8.random(in: 0...255) }
        let data = Data(bytes)
        UserDefaults.standard.set(data.hexString.lowercased(), forKey: phoneIdKey)
        return data
    }

    private func ensureCentral() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    // MARK: - 扫描与候选分级

    func startScan() {
        ensureCentral()
        candidates.removeAll()
        guard let central else { return }
        guard central.state == .poweredOn else {
            statusMessage = "请先开启系统蓝牙并授予权限"
            return
        }
        isScanning = true
        statusMessage = "正在扫描 AE3 Pro 双蓝牙（ZEEHOK1 / ZEEHOK2）…"

        // 同时收集已被 iOS 系统连接托管的 B354 / B555 / HID 1812 外设（解决已连 HID 时扫描不到的问题！）
        let sysConnected = central.retrieveConnectedPeripherals(withServices: [
            Self.ble1ServiceUUID, Self.ble2ServiceUUID, Self.hidServiceUUID
        ])
        for p in sysConnected {
            let name = (p.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let upper = name.uppercased()
            guard upper.hasPrefix("ZEEHO") || upper.hasPrefix("CFMOTO") else { continue }
            peripherals[p.identifier] = p
            let item = CandidateBikePeripheral(
                id: p.identifier,
                name: name,
                rssi: -52,
                hasB354: !upper.hasPrefix("ZEEHOK2"),
                hasB555: upper.hasPrefix("ZEEHOK2"),
                hasHID: true
            )
            if !candidates.contains(where: { $0.id == item.id }) {
                candidates.append(item)
            }
        }

        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, self.isScanning else { return }
            self.stopScan()
        }
    }

    func stopScan() {
        central?.stopScan()
        isScanning = false
        if !isConnected {
            statusMessage = candidates.isEmpty ? "未发现极核车机，请点亮仪表后重试" : "已发现 \(candidates.count) 个车机蓝牙通道"
        }
    }

    func disconnect() {
        isGaugeStreaming = false
        UIApplication.shared.isIdleTimerDisabled = false
        updateGpsTrackingState()
        if let p = activePeripheral {
            central?.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        controlWriteChar = nil
        controlNotifyChar = nil
        discoveredServices.removeAll()
        hidCharacteristics.removeAll()
        isConnected = false
        isAuthenticated = false
        connectedName = nil
        parser.clear()
        resumeAllContinuationsOnAbort()
    }

    // MARK: - 1. AE3 Pro 感应解锁 3.0 完整六步双蓝牙系统 HID 配对向导

    func runInductiveUnlock3DualPairing(vehicle: Vehicle, token: String, userId: String?) async {
        guard !pairingProgress.isRunning else { return }
        ensureCentral()
        for _ in 0..<15 {
            if central?.state == .poweredOn { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard let central, central.state == .poweredOn else {
            pairingProgress = InductivePairingProgress(
                isRunning: false, currentStep: 0, stepTitle: "蓝牙未就绪",
                detailText: "请先在 iPhone 设置中开启蓝牙并允许本应用访问蓝牙。",
                ble1Summary: "未执行", ble2Summary: "未执行", cloudSummary: "未执行", succeeded: false
            )
            return
        }

        // 确保拿到 encryptInfo（若首页缓存缺失则即时补拉一次 vehicleHomePage）
        var activeVehicle = vehicle
        if (activeVehicle.bleEncryptValue ?? "").isEmpty || (activeVehicle.bleAesKey ?? "").isEmpty {
            if let fresh = try? await ZeehoCloudClient.shared.fetchVehicleDetail(
                vin: vehicle.vinNo, token: token, userId: userId, ownerAccountId: vehicle.ownerAccountId
            ) {
                activeVehicle = vehicle.merged(with: fresh)
            }
        }

        guard let encryptHex = activeVehicle.bleEncryptValue, !encryptHex.isEmpty,
              let aesKey = activeVehicle.bleAesKey, !aesKey.isEmpty else {
            pairingProgress = InductivePairingProgress(
                isRunning: false, currentStep: 0, stepTitle: "缺少云端认证密钥",
                detailText: "云端未返回该车的蓝牙认证密钥（encryptInfo），请确认当前账号为车主账号并下拉刷新首页后重试。",
                ble1Summary: "缺少密钥", ble2Summary: "—", cloudSummary: "—", succeeded: false
            )
            return
        }

        let needDualBle = activeVehicle.inductiveUnlock3Flag || !(activeVehicle.hmiBluetoothMac ?? "").isEmpty
        let phoneHex = phoneIdentityBytes.hexString.lowercased()
        let cloudAlreadyHid = (activeVehicle.broadcastType == 2)

        pairingProgress = InductivePairingProgress(
            isRunning: true,
            currentStep: 1,
            stepTitle: "步骤 1/6 · 开启云端无感配置",
            detailText: "正在同步云端 airLock 开关并扫描 ZEEHOK1 (T-Box) 与 ZEEHOK2 (HMI 仪表)…",
            ble1Summary: "扫描中…",
            ble2Summary: needDualBle ? "等待中…" : "2.0 无需",
            cloudSummary: "开启中…",
            succeeded: false
        )

        // 步骤 1：开启云端 airLock/setting 并执行 4.5s 双通道扫描
        await ZeehoCloudClient.shared.enableInductiveUnlockCloudSetting(vin: activeVehicle.vinNo, token: token, userId: userId)
        let (ble1List, ble2List) = await collectDualRolePeripherals(vin: activeVehicle.vinNo, scanSeconds: 4.5)

        guard !ble1List.isEmpty else {
            pairingProgress.isRunning = false
            pairingProgress.stepTitle = "未发现 BLE1 (ZEEHOK1)"
            pairingProgress.detailText = "未扫到车机主蓝牙 ZEEHOK1。请点亮车辆仪表、贴近车头，并确保官方极核 App 已完全上滑退出后台（避免抢占单连接）后重试。"
            pairingProgress.ble1Summary = "未发现"
            return
        }

        // 步骤 2 & 3：连接 BLE1 -> 0x5A~0x5D 认证 -> 0x77 绑定 8B 身份 -> 0x78 切 HID -> 读写 0x1812 唤起 iOS 系统配对弹窗 -> 0x7F 核验
        pairingProgress.currentStep = 2
        pairingProgress.stepTitle = "步骤 2/6 · 认证并登记 BLE1 (ZEEHOK1)"
        var matchedBle1: CBPeripheral?
        var ble1DisplayName = ""

        for cand in ble1List.prefix(3) {
            let cname = cand.name ?? "ZEEHOK1"
            pairingProgress.detailText = "正在连接主控蓝牙 \(cname) 并执行 0x5A→0x5D 加密挑战认证…"
            let connectedOk = await connectAndDiscoverAsync(peripheral: cand)
            if !connectedOk || controlWriteChar == nil {
                disconnect()
                continue
            }
            let authOk = await performChallengeAuthAsync(encryptHex: encryptHex, aesKey: aesKey)
            if authOk {
                matchedBle1 = cand
                ble1DisplayName = cname
                UserDefaults.standard.set(cand.identifier.uuidString, forKey: savedBle1Prefix + activeVehicle.vinNo)
                break
            }
            disconnect()
        }

        guard let ble1Peripheral = matchedBle1 else {
            pairingProgress.isRunning = false
            pairingProgress.stepTitle = "BLE1 握手认证失败"
            pairingProgress.detailText = "连接 ZEEHOK1 后 0x5A→0x5D 认证未通过。请先在 iPhone「设置 → 蓝牙」忽略旧的 ZEEHOK1/ZEEHOK2 配对记录，再重新点击配对。"
            pairingProgress.ble1Summary = "认证失败"
            return
        }

        // 0x77 写入 8B 手机身份
        pairingProgress.detailText = "BLE1 (\(ble1DisplayName)) 认证通过，正在写入 8 字节钥匙身份 (0x77)…"
        let bindPayload = BikeFrameCodec.encodeBytesField(number: 1, value: phoneIdentityBytes)
        let bindAck = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.bindKey, payload: bindPayload, expectedAck: BikeFrameCodec.Cmd.bindKeyAck, timeoutSec: 5.5)
        guard bindAck != nil else {
            disconnect()
            pairingProgress.isRunning = false
            pairingProgress.stepTitle = "BLE1 钥匙写入超时 (0x77)"
            pairingProgress.detailText = "车机未响应 0x77 登记指令，请保持仪表常亮后重试。"
            pairingProgress.ble1Summary = "0x77 超时"
            return
        }

        if !cloudAlreadyHid {
            try? await Task.sleep(nanoseconds: 350_000_000)
            let hidPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
            _ = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.switchHID, payload: hidPayload, expectedAck: BikeFrameCodec.Cmd.switchHIDAck, timeoutSec: 3.0)
        }

        // 步骤 3：主动读取/订阅 0x1812 HID 加密特征，触发 iOS 系统原生「蓝牙配对请求」弹窗！
        pairingProgress.currentStep = 3
        pairingProgress.stepTitle = "步骤 3/6 · 唤起 BLE1 系统蓝牙配对弹窗"
        pairingProgress.detailText = "正在访问 ZEEHOK1 的 HID(0x1812) 安全特征以建立系统级无感解锁密钥，请在弹出的 iOS「蓝牙配对请求」中点击【配对】！"

        var (ble1HidOk, ble1HidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
        if !ble1HidOk && ble1HidDetail == "no_hid_1812" {
            // 刚发完 0x78 切换 HID 后需重连一次刷新 GATT 服务表以拿到 0x1812
            disconnect()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if await connectAndDiscoverAsync(peripheral: ble1Peripheral) {
                (ble1HidOk, ble1HidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
                if controlWriteChar != nil {
                    _ = await performChallengeAuthAsync(encryptHex: encryptHex, aesKey: aesKey)
                }
            }
        }
        let q1Status = await queryPairStatus0x7FAsync(role: 1)
        pairingProgress.ble1Summary = "\(ble1DisplayName) · 认证✓ · 0x77✓ · 系统HID\(ble1HidOk ? "✓" : "(\(ble1HidDetail))") · 0x7F:\(q1Status)"
        DiagnosticsStore.log("BLE3", "BLE1 完成：\(pairingProgress.ble1Summary)", level: .ok)

        // 步骤 4：AE3 Pro 第二路 BLE2 (ZEEHOK2 / HMI 仪表) 独立认证 + 0x77 + 第二次系统 0x1812 HID 配对弹窗！
        var ble2PairedOk = !needDualBle
        if needDualBle {
            disconnect()
            try? await Task.sleep(nanoseconds: 450_000_000)
            pairingProgress.currentStep = 4
            pairingProgress.stepTitle = "步骤 4/6 · 配对第二路 BLE2 (ZEEHOK2)"
            pairingProgress.detailText = "正在扫描并连接仪表蓝牙 ZEEHOK2，若弹出第二次「蓝牙配对请求」请继续点击【配对】！"

            let (_, freshBle2) = await collectDualRolePeripherals(vin: activeVehicle.vinNo, scanSeconds: 3.5)
            var mergedBle2: [CBPeripheral] = []
            var seen2 = Set<UUID>([ble1Peripheral.identifier])
            for p in (ble2List + freshBle2) where seen2.insert(p.identifier).inserted {
                mergedBle2.append(p)
            }

            if mergedBle2.isEmpty {
                pairingProgress.ble2Summary = "未扫到 ZEEHOK2（请保持仪表亮屏后重试）"
                DiagnosticsStore.log("BLE3", "未发现第二路 ZEEHOK2", level: .warn)
            } else {
                for cand2 in mergedBle2.prefix(3) {
                    let cname2 = cand2.name ?? "ZEEHOK2"
                    if !(await connectAndDiscoverAsync(peripheral: cand2)) {
                        disconnect()
                        continue
                    }
                    UserDefaults.standard.set(cand2.identifier.uuidString, forKey: savedBle2Prefix + activeVehicle.vinNo)

                    var b2Auth = false
                    var b2Bind = false
                    if controlWriteChar != nil {
                        b2Auth = await performChallengeAuthAsync(encryptHex: encryptHex, aesKey: aesKey)
                        if b2Auth {
                            let ack2 = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.bindKey, payload: bindPayload, expectedAck: BikeFrameCodec.Cmd.bindKeyAck, timeoutSec: 5.0)
                            b2Bind = (ack2 != nil)
                            if !cloudAlreadyHid {
                                let hidPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
                                _ = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.switchHID, payload: hidPayload, expectedAck: BikeFrameCodec.Cmd.switchHIDAck, timeoutSec: 2.5)
                            }
                        }
                    }

                    var (b2HidOk, b2HidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
                    if !b2HidOk && b2HidDetail == "no_hid_1812" {
                        disconnect()
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        if await connectAndDiscoverAsync(peripheral: cand2) {
                            (b2HidOk, b2HidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
                        }
                    }
                    ble2PairedOk = b2Bind || b2HidOk
                    pairingProgress.ble2Summary = "\(cname2) · \(controlWriteChar != nil ? "0x77\(b2Bind ? "✓" : "×") · " : "纯HID · ")系统HID\(b2HidOk ? "✓" : "(\(b2HidDetail))")"
                    DiagnosticsStore.log("BLE3", "BLE2 完成：\(pairingProgress.ble2Summary)", level: .ok)
                    break
                }
            }
        }

        // 步骤 5：云端 3.0 白名单备案
        pairingProgress.currentStep = 5
        pairingProgress.stepTitle = "步骤 5/6 · 云端 3.0 钥匙白名单备案"
        pairingProgress.detailText = "正在向极核云端提交 airLock/save (type=3.0) 白名单备案…"
        var cloudOk = false
        do {
            try await ZeehoCloudClient.shared.saveInductiveUnlockCloud(
                vin: activeVehicle.vinNo,
                phoneIdentityHex: phoneHex,
                isGen3: needDualBle,
                token: token,
                userId: userId
            )
            cloudOk = true
            pairingProgress.cloudSummary = "云端 \(needDualBle ? "3.0" : "2.0") 备案成功 ✓"
        } catch {
            pairingProgress.cloudSummary = "备案异常：\(error.localizedDescription)"
        }

        // 步骤 6：回连 BLE1 开启周期遥测保活
        pairingProgress.currentStep = 6
        pairingProgress.stepTitle = "步骤 6/6 · 回连主控开启无感保活"
        disconnect()
        try? await Task.sleep(nanoseconds: 350_000_000)
        if await connectAndDiscoverAsync(peripheral: ble1Peripheral), controlWriteChar != nil {
            if await performChallengeAuthAsync(encryptHex: encryptHex, aesKey: aesKey) {
                let periodPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 1)
                _ = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.telemetryStart, payload: periodPayload, expectedAck: BikeFrameCodec.Cmd.telemetryAck, timeoutSec: 2.5)
            }
        }

        let allGood = ble1HidOk && ble2PairedOk && cloudOk
        pairingProgress.isRunning = false
        pairingProgress.succeeded = allGood
        pairingProgress.stepTitle = allGood ? "AE3 Pro 双蓝牙无感解锁 3.0 配对完成！" : "双蓝牙流程已执行完毕（请核对下方状态）"
        pairingProgress.detailText = allGood
            ? "ZEEHOK1 与 ZEEHOK2 均已完成密钥登记与 iOS 系统级蓝牙配对，锁屏靠近车辆即可无感解锁！"
            : "请打开 iPhone「设置 → 蓝牙」确认 ZEEHOK1 与 ZEEHOK2 均显示为「已连接 / 已配对」；若某一路未弹窗，请先在系统蓝牙中点击「忽略此设备」后重新运行一次本向导。"
    }

    // MARK: - 2. 蓝牙孪生仪表会话（0x5A~0x5D -> 0x72 -> 0xF3 6Hz 实时流 + GPS 车速融合）

    func startTwinGaugeSession(vehicle: Vehicle) async {
        ensureCentral()
        guard let central, central.state == .poweredOn else {
            statusMessage = "请先开启系统蓝牙"
            return
        }
        guard let enc = vehicle.bleEncryptValue, !enc.isEmpty,
              let key = vehicle.bleAesKey, !key.isEmpty else {
            statusMessage = "缺少车辆蓝牙密钥，请先回首页下拉刷新"
            return
        }

        UIApplication.shared.isIdleTimerDisabled = true
        updateGpsTrackingState(forceActive: true)

        if !isConnected || !isAuthenticated {
            statusMessage = "正在搜索并连接车机主蓝牙 ZEEHOK1…"
            let (ble1List, _) = await collectDualRolePeripherals(vin: vehicle.vinNo, scanSeconds: 3.5)
            guard let target = ble1List.first else {
                statusMessage = "未发现车机蓝牙，请靠近车辆并点亮仪表"
                return
            }
            guard await connectAndDiscoverAsync(peripheral: target), controlWriteChar != nil else {
                statusMessage = "车机连接或特征发现失败"
                return
            }
            guard await performChallengeAuthAsync(encryptHex: enc, aesKey: key) else {
                statusMessage = "车机蓝牙握手认证未通过"
                return
            }
            UserDefaults.standard.set(target.identifier.uuidString, forKey: savedBle1Prefix + vehicle.vinNo)
        }

        // 发送 0x72 开启虚拟孪生仪表高频帧 0xF3
        let payload = BikeFrameCodec.encodeVarintField(number: 1, value: 1)
        sendRawFrame(BikeFrameCodec.encode(command: BikeFrameCodec.Cmd.openVirtualGauge, payload: payload))
        isGaugeStreaming = true
        statusMessage = "孪生仪表实时流已开启（\(connectedName ?? "ZEEHOK1")）"
        DiagnosticsStore.log("GAUGE", "已发送 0x72 开启蓝牙孪生仪表实时遥测", level: .ok)
    }

    func stopTwinGaugeSession() {
        if isConnected, isAuthenticated {
            let payload = BikeFrameCodec.encodeVarintField(number: 1, value: 0)
            sendRawFrame(BikeFrameCodec.encode(command: BikeFrameCodec.Cmd.openVirtualGauge, payload: payload))
        }
        isGaugeStreaming = false
        UIApplication.shared.isIdleTimerDisabled = false
        updateGpsTrackingState()
    }

    // MARK: - 3. 自定义音效 BLE2 (B555) 分块下发

    func pushCustomAudioMp3Data(_ mp3Data: Data, to vehicle: Vehicle) async throws {
        guard !mp3Data.isEmpty, mp3Data.count <= 800_000 else {
            throw ZeehoAPIError.decoding("音效文件大小需在 800 KB 以内")
        }
        audioTransferProgress = 0.02
        defer { audioTransferProgress = nil }

        let (_, ble2List) = await collectDualRolePeripherals(vin: vehicle.vinNo, scanSeconds: 3.5)
        guard let target = ble2List.first else {
            throw ZeehoAPIError.network("未发现仪表蓝牙 ZEEHOK2，请点亮仪表后贴近车头重试")
        }
        guard await connectAndDiscoverAsync(peripheral: target), let writeChar = controlWriteChar else {
            throw ZeehoAPIError.network("ZEEHOK2 控制特征不可用")
        }
        if let enc = vehicle.bleEncryptValue, let key = vehicle.bleAesKey, !enc.isEmpty, !key.isEmpty {
            _ = await performChallengeAuthAsync(encryptHex: enc, aesKey: key)
        }

        let chunkSize = 180
        let totalChunks = (mp3Data.count + chunkSize - 1) / chunkSize
        for idx in 0..<totalChunks {
            let start = idx * chunkSize
            let end = min(mp3Data.count, start + chunkSize)
            let slice = mp3Data.subdata(in: start..<end)
            var pb = BikeFrameCodec.encodeVarintField(number: 1, value: UInt64(idx))
            pb.append(BikeFrameCodec.encodeVarintField(number: 2, value: UInt64(totalChunks)))
            pb.append(BikeFrameCodec.encodeBytesField(number: 3, value: slice))
            let frame = BikeFrameCodec.encode(command: BikeFrameCodec.Cmd.customAudioChunk, payload: pb)
            let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
            activePeripheral?.writeValue(frame, for: writeChar, type: writeType)
            audioTransferProgress = Double(idx + 1) / Double(totalChunks)
            try? await Task.sleep(nanoseconds: 45_000_000)
        }
        DiagnosticsStore.log("AUDIO", "自定义音效分块传输完成（\(totalChunks) 包 / \(mp3Data.count) 字节）", level: .ok)
    }

    // MARK: - 内部异步蓝牙原语

    private func collectDualRolePeripherals(vin: String, scanSeconds: Double) async -> (ble1: [CBPeripheral], ble2: [CBPeripheral]) {
        guard let central, central.state == .poweredOn else { return ([], []) }
        var pool: [UUID: CBPeripheral] = [:]

        // 1. 已记住的 BLE1 / BLE2 UUID
        var savedUUIDs: [UUID] = []
        if let s1 = UserDefaults.standard.string(forKey: savedBle1Prefix + vin), let u1 = UUID(uuidString: s1) { savedUUIDs.append(u1) }
        if let s2 = UserDefaults.standard.string(forKey: savedBle2Prefix + vin), let u2 = UUID(uuidString: s2) { savedUUIDs.append(u2) }
        if !savedUUIDs.isEmpty {
            for p in central.retrievePeripherals(withIdentifiers: savedUUIDs) {
                pool[p.identifier] = p
                peripherals[p.identifier] = p
            }
        }

        // 2. 系统已连接托管的 B354 / B555 / HID 1812 外设
        for p in central.retrieveConnectedPeripherals(withServices: [Self.ble1ServiceUUID, Self.ble2ServiceUUID, Self.hidServiceUUID]) {
            let u = (p.name ?? "").uppercased()
            if u.hasPrefix("ZEEHO") || u.hasPrefix("CFMOTO") {
                pool[p.identifier] = p
                peripherals[p.identifier] = p
            }
        }

        // 3. 实时空中扫描
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        try? await Task.sleep(nanoseconds: UInt64(scanSeconds * 1_000_000_000))
        central.stopScan()

        for cand in candidates {
            if let p = peripherals[cand.id] {
                pool[cand.id] = p
            }
        }

        var ble1: [CBPeripheral] = []
        var ble2: [CBPeripheral] = []
        let saved2Id = UserDefaults.standard.string(forKey: savedBle2Prefix + vin)

        for p in pool.values {
            let name = (p.name ?? "").uppercased()
            let candMeta = candidates.first(where: { $0.id == p.identifier })
            if name.hasPrefix("ZEEHOK2") || candMeta?.isBle2Hmi == true || p.identifier.uuidString == saved2Id {
                ble2.append(p)
            } else {
                ble1.append(p)
            }
        }
        ble1.sort { (($0.name ?? "").uppercased().hasPrefix("ZEEHOK1") ? 1 : 0) > (($1.name ?? "").uppercased().hasPrefix("ZEEHOK1") ? 1 : 0) }
        ble2.sort { (($0.name ?? "").uppercased().hasPrefix("ZEEHOK2") ? 1 : 0) > (($1.name ?? "").uppercased().hasPrefix("ZEEHOK2") ? 1 : 0) }
        return (ble1, ble2)
    }

    private func connectAndDiscoverAsync(peripheral: CBPeripheral) async -> Bool {
        guard let central else { return false }
        resumeAllContinuationsOnAbort()
        activePeripheral = peripheral
        peripheral.delegate = self
        controlWriteChar = nil
        controlNotifyChar = nil
        discoveredServices.removeAll()
        hidCharacteristics.removeAll()
        parser.clear()
        isAuthenticated = false

        let physConnected: Bool = await withCheckedContinuation { cont in
            self.connectContinuation = cont
            central.connect(peripheral, options: nil)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 7_000_000_000)
                if let pending = self?.connectContinuation {
                    self?.connectContinuation = nil
                    pending.resume(returning: false)
                }
            }
        }
        guard physConnected else { return false }

        let servicesReady: Bool = await withCheckedContinuation { cont in
            self.serviceReadyContinuation = cont
            peripheral.discoverServices(nil)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if let pending = self?.serviceReadyContinuation {
                    self?.serviceReadyContinuation = nil
                    pending.resume(returning: !(self?.discoveredServices.isEmpty ?? true))
                }
            }
        }
        return servicesReady
    }

    private func performChallengeAuthAsync(encryptHex: String, aesKey: String) async -> Bool {
        guard controlWriteChar != nil else { return false }
        activeAesKey = aesKey
        let cleanEnc = encryptHex.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawEncrypt = Data(hexString: cleanEnc) ?? Data(cleanEnc.utf8)
        let pb = BikeFrameCodec.encodeBytesField(number: 1, value: rawEncrypt)

        guard let challengeFrame = await sendAndWaitFrameAsync(
            command: BikeFrameCodec.Cmd.authStart,
            payload: pb,
            expectedAck: BikeFrameCodec.Cmd.authChallenge,
            timeoutSec: 5.0
        ) else {
            return false
        }
        guard let pin = BikeFrameCodec.solveChallenge(payload: challengeFrame.payload, aesKeyText: aesKey) else {
            return false
        }
        let respPb = BikeFrameCodec.encodeBytesField(number: 1, value: pin)
        guard let resultFrame = await sendAndWaitFrameAsync(
            command: BikeFrameCodec.Cmd.authResponse,
            payload: respPb,
            expectedAck: BikeFrameCodec.Cmd.authResult,
            timeoutSec: 5.0
        ) else {
            return false
        }
        let code = BikeFrameCodec.parseResultVarint(payload: resultFrame.payload)
        isAuthenticated = (code == 0)
        return isAuthenticated
    }

    private func queryPairStatus0x7FAsync(role: UInt64) async -> String {
        guard controlWriteChar != nil, isAuthenticated else { return "skip" }
        var pb = BikeFrameCodec.encodeVarintField(number: 1, value: role)
        pb.append(BikeFrameCodec.encodeBytesField(number: 2, value: phoneIdentityBytes))
        guard let ack = await sendAndWaitFrameAsync(
            command: BikeFrameCodec.Cmd.pairStatusQuery,
            payload: pb,
            expectedAck: BikeFrameCodec.Cmd.pairStatusAck,
            timeoutSec: 3.0
        ) else {
            return "timeout"
        }
        let code = BikeFrameCodec.parseResultVarint(payload: ack.payload)
        return code == 0 ? "ok" : "code_\(code)"
    }

    /// 主动读取/订阅 0x1812 HID 加密特征（2A4B / 2A4D / 2A4A），迫使 iOS CoreBluetooth 弹出系统级「蓝牙配对请求」完成 SMP LTK 绑定！
    private func triggerSystemHidBondingAsync(timeoutSec: Double) async -> (Bool, String) {
        guard let p = activePeripheral else { return (false, "disconnected") }
        guard !hidCharacteristics.isEmpty else { return (false, "no_hid_1812") }

        // 按安全触发优先级排序：Report Map (2A4B) -> Report (2A4D) -> HID Info (2A4A) -> 其它可读特征
        let sorted = hidCharacteristics.sorted { a, b in
            func rank(_ u: CBUUID) -> Int {
                if u == Self.hidReportMapUUID { return 0 }
                if u == Self.hidReportUUID { return 1 }
                if u == Self.hidInfoUUID { return 2 }
                return 3
            }
            return rank(a.uuid) < rank(b.uuid)
        }

        return await withCheckedContinuation { cont in
            self.hidBondContinuation = cont
            for ch in sorted {
                if ch.properties.contains(.read) {
                    p.readValue(for: ch)
                }
                if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                    p.setNotifyValue(true, for: ch)
                }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSec * 1_000_000_000))
                if let pending = self?.hidBondContinuation {
                    self?.hidBondContinuation = nil
                    pending.resume(returning: (false, "bond_timeout"))
                }
            }
        }
    }

    private func sendAndWaitFrameAsync(command: UInt8, payload: Data, expectedAck: UInt8, timeoutSec: Double) async -> BikeFrameCodec.Frame? {
        guard controlWriteChar != nil else { return nil }
        return await withCheckedContinuation { cont in
            self.awaitedCommand = expectedAck
            self.frameContinuation = cont
            self.sendRawFrame(BikeFrameCodec.encode(command: command, payload: payload))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSec * 1_000_000_000))
                if self?.awaitedCommand == expectedAck, let pending = self?.frameContinuation {
                    self?.awaitedCommand = nil
                    self?.frameContinuation = nil
                    pending.resume(returning: nil)
                }
            }
        }
    }

    private func sendRawFrame(_ frameData: Data) {
        guard let p = activePeripheral, let w = controlWriteChar else { return }
        let writeType: CBCharacteristicWriteType = w.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(frameData, for: w, type: writeType)
    }

    private func resumeAllContinuationsOnAbort() {
        if let c = connectContinuation { connectContinuation = nil; c.resume(returning: false) }
        if let s = serviceReadyContinuation { serviceReadyContinuation = nil; s.resume(returning: false) }
        if let f = frameContinuation { awaitedCommand = nil; frameContinuation = nil; f.resume(returning: nil) }
        if let h = hidBondContinuation { hidBondContinuation = nil; h.resume(returning: (false, "disconnected")) }
    }

    private func updateGpsTrackingState(forceActive: Bool = false) {
        let shouldRun = (forceActive || isGaugeStreaming) && gpsSpeedMode != .off
        if shouldRun {
            if locationManager == nil {
                let mgr = CLLocationManager()
                mgr.delegate = self
                mgr.desiredAccuracy = kCLLocationAccuracyBestForNavigation
                locationManager = mgr
            }
            if locationManager?.authorizationStatus == .notDetermined {
                locationManager?.requestWhenInUseAuthorization()
            }
            locationManager?.startUpdatingLocation()
        } else {
            locationManager?.stopUpdatingLocation()
            gpsSpeedKph = 0
        }
    }
}

extension ZeehoBleVehicleManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.bluetoothState = central.state
            if central.state != .poweredOn {
                self.isScanning = false
                self.isConnected = false
                self.resumeAllContinuationsOnAbort()
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = ((advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let upper = name.uppercased()
        let hasB354 = services.contains(Self.ble1ServiceUUID) || services.contains(CBUUID(string: "B354"))
        let hasB555 = services.contains(Self.ble2ServiceUUID) || services.contains(CBUUID(string: "B555"))
        let isZeeho = upper.hasPrefix("ZEEHOK") || upper.hasPrefix("ZEEHO") || upper.hasPrefix("CFMOTO") || hasB354 || hasB555
        guard isZeeho else { return }

        let hasHID = services.contains(Self.hidServiceUUID)
        let rssiVal = RSSI.intValue == 127 ? -95 : RSSI.intValue

        Task { @MainActor in
            self.peripherals[peripheral.identifier] = peripheral
            let item = CandidateBikePeripheral(
                id: peripheral.identifier,
                name: name.isEmpty ? "ZEEHO-\(peripheral.identifier.uuidString.prefix(6))" : name,
                rssi: rssiVal,
                hasB354: hasB354 || upper.hasPrefix("ZEEHOK1"),
                hasB555: hasB555 || upper.hasPrefix("ZEEHOK2"),
                hasHID: hasHID
            )
            if let idx = self.candidates.firstIndex(where: { $0.id == item.id }) {
                self.candidates[idx] = item
            } else {
                self.candidates.append(item)
            }
            self.candidates.sort { $0.rssi > $1.rssi }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.isConnected = true
            self.connectedName = peripheral.name ?? "ZEEHO"
            if let cont = self.connectContinuation {
                self.connectContinuation = nil
                cont.resume(returning: true)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.isConnected = false
            self.resumeAllContinuationsOnAbort()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            if self.activePeripheral?.identifier == peripheral.identifier {
                self.isConnected = false
                self.isAuthenticated = false
                self.isGaugeStreaming = false
                self.connectedName = nil
                self.resumeAllContinuationsOnAbort()
            }
        }
    }
}

extension ZeehoBleVehicleManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard error == nil, let services = peripheral.services, !services.isEmpty else {
                if let cont = self.serviceReadyContinuation {
                    self.serviceReadyContinuation = nil
                    cont.resume(returning: false)
                }
                return
            }
            self.discoveredServices = services
            for svc in services {
                peripheral.discoverCharacteristics(nil, for: svc)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            let chars = service.characteristics ?? []
            if service.uuid == Self.ble1ServiceUUID || service.uuid.uuidString.uppercased().contains("B354") {
                for ch in chars {
                    if ch.uuid == Self.ble1WriteUUID || ch.uuid.uuidString.uppercased().contains("B356") { self.controlWriteChar = ch }
                    if ch.uuid == Self.ble1NotifyUUID || ch.uuid.uuidString.uppercased().contains("B357") {
                        self.controlNotifyChar = ch
                        peripheral.setNotifyValue(true, for: ch)
                    }
                }
            } else if service.uuid == Self.ble2ServiceUUID || service.uuid.uuidString.uppercased().contains("B555") {
                for ch in chars {
                    if (ch.uuid == Self.ble2WriteUUID || ch.uuid.uuidString.uppercased().contains("B557")) && self.controlWriteChar == nil {
                        self.controlWriteChar = ch
                    }
                    if (ch.uuid == Self.ble2NotifyUUID || ch.uuid.uuidString.uppercased().contains("B558")) && self.controlNotifyChar == nil {
                        self.controlNotifyChar = ch
                        peripheral.setNotifyValue(true, for: ch)
                    }
                }
            } else if service.uuid == Self.hidServiceUUID {
                for ch in chars where !self.hidCharacteristics.contains(where: { $0.uuid == ch.uuid }) {
                    self.hidCharacteristics.append(ch)
                }
            }

            let allDiscovered = self.discoveredServices.allSatisfy { $0.characteristics != nil }
            if allDiscovered, self.controlNotifyChar == nil {
                if let cont = self.serviceReadyContinuation {
                    self.serviceReadyContinuation = nil
                    cont.resume(returning: true)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if characteristic.service?.uuid == Self.hidServiceUUID {
                if let cont = self.hidBondContinuation {
                    self.hidBondContinuation = nil
                    if let error {
                        cont.resume(returning: (false, "hid_notify_err:\(error.localizedDescription)"))
                    } else {
                        cont.resume(returning: (true, "hid_notified"))
                    }
                }
                return
            }
            if characteristic.uuid == self.controlNotifyChar?.uuid {
                if let cont = self.serviceReadyContinuation {
                    self.serviceReadyContinuation = nil
                    cont.resume(returning: error == nil)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if characteristic.service?.uuid == Self.hidServiceUUID {
                if let cont = self.hidBondContinuation {
                    self.hidBondContinuation = nil
                    if let error {
                        cont.resume(returning: (false, "hid_read_err:\(error.localizedDescription)"))
                    } else {
                        cont.resume(returning: (true, "hid_read_ok"))
                    }
                }
                return
            }
            guard error == nil, let value = characteristic.value, !value.isEmpty else { return }
            let frames = self.parser.feed(value)
            for frame in frames {
                if frame.command == BikeFrameCodec.Cmd.periodicTelemetry || frame.command == BikeFrameCodec.Cmd.dashTelemetry {
                    self.telemetry = BikeFrameCodec.parseTelemetry(frame: frame, existing: self.telemetry)
                }
                if let expected = self.awaitedCommand, frame.command == expected, let cont = self.frameContinuation {
                    self.awaitedCommand = nil
                    self.frameContinuation = nil
                    cont.resume(returning: frame)
                }
            }
        }
    }
}

extension ZeehoBleVehicleManager: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        let kph = latest.speed >= 0 ? (latest.speed * 3.6) : 0
        Task { @MainActor in
            self.gpsSpeedKph = kph
        }
    }
}
