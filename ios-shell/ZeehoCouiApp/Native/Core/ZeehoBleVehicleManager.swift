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
        static let bleRssiResult: UInt8 = 0x18
        static let mmiRssiResult: UInt8 = 0x19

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
        var hasLiveBleSpeed: Bool = false
        var powerWatts: Int = 0
        var odometerRaw: Int?
        var gearMode: Int = 1
        var modeRaw: Int?
        var readyFlag: Bool = false
        var lastCommand: UInt8 = 0
        var lastFieldSummary: String = ""
        var lastFdSummary: String = ""
        var updatedAt: Date = Date()

        var gearDisplayLabel: String {
            guard let raw = modeRaw else { return "GEAR \(gearMode)" }
            switch raw {
            case 0: return "ECO H"
            case 3: return "ECO"
            case 15, 35: return "STREET"
            case 19: return "SPORT"
            case 32: return "驻车"
            case 34: return "P 档"
            case 51: return "助力"
            case 1...5: return "GEAR \(raw)"
            default: return "MODE \(raw)"
            }
        }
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

    private static func decodeNumericSpeed(field: ProtoField) -> Int? {
        switch field.wireType {
        case 0:
            if field.varint <= 260 {
                return Int(field.varint)
            } else if field.varint <= 2600 {
                return Int((Double(field.varint) / 10.0).rounded())
            } else if field.varint <= 26000 {
                return Int((Double(field.varint) / 100.0).rounded())
            }
            return nil
        case 5:
            let f = Double(Float(bitPattern: UInt32(truncatingIfNeeded: field.varint)))
            if f.isFinite, (0.0...260.0).contains(f) {
                return Int(f.rounded())
            }
            return nil
        case 1:
            let d = Double(bitPattern: field.varint)
            if d.isFinite, (0.0...260.0).contains(d) {
                return Int(d.rounded())
            }
            return nil
        default:
            return nil
        }
    }

    static func parseTelemetry(frame: Frame, existing: TelemetryReading) -> TelemetryReading {
        var reading = existing
        reading.lastCommand = frame.command
        reading.updatedAt = Date()
        let fields = decodeFields(frame.payload)

        if frame.command == Cmd.periodicTelemetry {
            var fdParts: [String] = []
            for field in fields {
                fdParts.append("f\(field.number)(w\(field.wireType))=\(field.varint)")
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
                case 7, 8:
                    if !reading.hasLiveBleSpeed, let spd = decodeNumericSpeed(field: field), spd > 0 {
                        reading.speedKph = spd
                        reading.hasLiveBleSpeed = true
                    }
                default: break
                }
            }
            if !fdParts.isEmpty {
                reading.lastFdSummary = fdParts.joined(separator: " ")
            }
        } else if frame.command == Cmd.dashTelemetry {
            var sawSpeed = false
            var presentNumbers = Set<Int>()
            var allKnownVarint = !fields.isEmpty
            var summaryParts: [String] = []
            for field in fields {
                presentNumbers.insert(field.number)
                if !(1...6).contains(field.number) || field.wireType != 0 {
                    allKnownVarint = false
                }
                summaryParts.append("f\(field.number)(w\(field.wireType))=\(field.varint)")
                switch field.number {
                case 1:
                    if let spd = decodeNumericSpeed(field: field) {
                        reading.speedKph = spd
                        sawSpeed = true
                        if spd > 0 { reading.hasLiveBleSpeed = true }
                    }
                case 2 where field.wireType == 0:
                    if field.varint <= 100_000 { reading.powerWatts = Int(field.varint) - 1500 }
                case 2 where field.wireType == 5:
                    let pw = Double(Float(bitPattern: UInt32(truncatingIfNeeded: field.varint)))
                    if pw.isFinite, (-10_000...50_000).contains(pw) { reading.powerWatts = Int(pw.rounded()) }
                case 3 where field.wireType == 0:
                    reading.odometerRaw = Int(field.varint)
                case 4 where field.wireType == 0:
                    if field.varint <= 100 { reading.socPercent = Double(field.varint) }
                case 5 where field.wireType == 0:
                    reading.modeRaw = Int(field.varint)
                    if field.varint <= 10 { reading.gearMode = max(1, Int(field.varint)) }
                case 6 where field.wireType == 0:
                    reading.readyFlag = field.varint != 0
                default: break
                }
            }
            if !summaryParts.isEmpty {
                reading.lastFieldSummary = summaryParts.joined(separator: " ")
            }
            // 仅在严格符合已知完整 DashResult 布局（含 field 2/3/4 且全为 1..6 varint）时，才将缺省 field 1 归零，杜绝半包把实时车速误清成 0！
            let isCompleteDashLayout = allKnownVarint
                && presentNumbers.contains(2)
                && presentNumbers.contains(3)
                && presentNumbers.contains(4)
            if !sawSpeed && isCompleteDashLayout {
                reading.speedKph = 0
            }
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
    nonisolated static let hidProtocolModeUUID = CBUUID(string: "2A4E")
    nonisolated static let fff0ServiceUUID = CBUUID(string: "FFF0")

    struct CandidateBikePeripheral: Identifiable, Equatable {
        let id: UUID
        var name: String
        var rssi: Int
        var hasB354: Bool
        var hasB555: Bool
        var hasHID: Bool
        var manufacturerDataHex: String = ""

        var isBle2Hmi: Bool {
            let u = name.uppercased()
            return u.hasPrefix("ZEEHOK2") || u.contains("HMI") || (hasB555 && !hasB354)
        }

        var roleBadge: String {
            let u = name.uppercased()
            if u.hasPrefix("ZEEHOK1") { return "BLE1 · T-Box 主控" }
            if u.hasPrefix("ZEEHOK2") || u.contains("HMI") { return "BLE2 · HMI 仪表" }
            if hasB354 { return "BLE1 · 车机认证" }
            if hasB555 { return "BLE2 · 仪表通道" }
            if hasHID { return "HID 1812 通道" }
            return "极核车机"
        }
    }

    struct InductivePairingProgress: Equatable {
        var isRunning: Bool = false
        var currentStep: Int = 0 // 0..6
        var stepTitle: String = "准备就绪"
        var detailText: String = "请靠近车辆并点亮仪表屏幕，完全退出其他控车 App 后台后点击「一键配对双蓝牙 3.0」。"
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
    @Published private(set) var isBluetoothKeyConnected = false
    @Published private(set) var bluetoothKeyConnectedName: String?
    @Published private(set) var isCalibratingDistance = false
    @Published private(set) var calibrationLiveRssi: Int?
    @Published private(set) var calibrationBle1Rssi: Int?
    @Published private(set) var calibrationBle2Rssi: Int?
    @Published private(set) var calibrationSamplesCount: Int = 0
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

    /// 融合 BLE 表显速度（叠加后轮胎径修正）与 GPS 真实速度的最终孪生仪表车速：
    /// 若部分车机固件 0xF3 仅推送功率而未携带轮速（bleSpd == 0），骑行中自动无缝采用 GPS 实测车速，绝不卡死在 0 km/h！
    var effectiveGaugeSpeedKph: Int {
        let tireFactor = NativeAppState.shared.rearTireSpec.factor
        let bleSpd = telemetry.speedKph > 0 ? Int((Double(telemetry.speedKph) * tireFactor).rounded()) : 0
        switch gpsSpeedMode {
        case .off:
            return bleSpd
        case .above45:
            if (bleSpd >= 45 || gpsSpeedKph >= 45.0) && gpsSpeedKph > 1.0 {
                return Int(gpsSpeedKph.rounded())
            }
            if bleSpd == 0 && gpsSpeedKph >= 1.5 {
                return Int(gpsSpeedKph.rounded())
            }
            return bleSpd
        case .always:
            return gpsSpeedKph > 0.8 ? Int(gpsSpeedKph.rounded()) : bleSpd
        }
    }

    /// 当前主表盘速度的数据来源标签（方便直观看清是 BLE 轮速还是 GPS 融合/自动补位）
    var effectiveGaugeSpeedSourceLabel: String {
        let bleSpd = telemetry.speedKph
        switch gpsSpeedMode {
        case .off:
            return "BLE 轮速"
        case .above45:
            if (bleSpd >= 45 || gpsSpeedKph >= 45.0) && gpsSpeedKph > 1.0 {
                return "GPS 真实高速"
            }
            if bleSpd == 0 && gpsSpeedKph >= 1.5 {
                return "GPS 自动补位"
            }
            return bleSpd > 0 ? "BLE 轮速" : "BLE+GPS 待机"
        case .always:
            return gpsSpeedKph > 0.8 ? "GPS 实测" : "BLE 待机"
        }
    }

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var discoveredMfgData: [UUID: Data] = [:]
    private var discoveredAdvServices: [UUID: [CBUUID]] = [:]
    private var activePeripheral: CBPeripheral?
    private var controlWriteChar: CBCharacteristic?
    private var controlNotifyChar: CBCharacteristic?
    private var discoveredServices: [CBService] = []
    private var pendingCharDiscoveryCount: Int = 0
    private var hidCharacteristics: [CBCharacteristic] = []

    private let parser = BikeFrameCodec.StreamParser()
    private var locationManager: CLLocationManager?

    // 异步挂起续体（用于串联连接、服务发现、帧应答与顺序式 0x1812 HID 配对弹窗）
    private var connectContinuation: CheckedContinuation<Bool, Never>?
    private var serviceReadyContinuation: CheckedContinuation<Bool, Never>?
    private var awaitedCommand: UInt8?
    private var frameContinuation: CheckedContinuation<BikeFrameCodec.Frame?, Never>?
    private var pendingReadCharUUID: CBUUID?
    private var readContinuation: CheckedContinuation<(Data?, String), Never>?
    private var pendingNotifyCharUUID: CBUUID?
    private var notifyContinuation: CheckedContinuation<(Bool, String), Never>?
    private var rssiReadContinuation: CheckedContinuation<Int?, Never>?
    private var lastMonitoredVehicle: Vehicle?
    private var calibrationCollector: [(role: Int, rssi: Int)] = []
    private var activeAesKey: String = ""
    private var scanVehicleHintMac1: String = ""
    private var scanVehicleHintMac2: String = ""
    private var scanVehicleHintVin: String = ""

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

    struct DistanceCalibrationRecord: Codable, Equatable {
        let vin: String
        let avgRssi: Int
        let ble1Rssi: Int?
        let ble2Rssi: Int?
        let estimatedMeters: Double
        let calibratedAt: Date
    }

    static func loadCalibrationRecord(for vin: String) -> DistanceCalibrationRecord? {
        guard !vin.isEmpty,
              let data = UserDefaults.standard.data(forKey: "zeehocoui.inductive.distance_calib.v1.\(vin)"),
              let rec = try? JSONDecoder().decode(DistanceCalibrationRecord.self, from: data) else {
            return nil
        }
        return rec
    }

    static func saveCalibrationRecord(_ record: DistanceCalibrationRecord) {
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: "zeehocoui.inductive.distance_calib.v1.\(record.vin)")
        }
    }

    static func estimateDistanceMeters(fromRssi rssi: Int) -> Double {
        // 典型蓝牙 1 米基准约 -55 dBm，环境路径损耗指数约 2.4
        let ratio = (-55.0 - Double(rssi)) / (10.0 * 2.4)
        let meters = pow(10.0, ratio)
        return min(15.0, max(0.3, (meters * 10.0).rounded() / 10.0))
    }

    /// 零功耗实时检测当前车辆蓝牙钥匙连接状态（同时覆盖 App 内 GATT 连接与 iOS 系统级 HID 蓝牙钥匙连接）
    func refreshBluetoothKeyConnectionStatus(vehicle: Vehicle? = nil, allowCreateCentral: Bool = false) {
        if let vehicle {
            lastMonitoredVehicle = vehicle
        }
        let target = vehicle ?? lastMonitoredVehicle

        if isConnected {
            isBluetoothKeyConnected = true
            bluetoothKeyConnectedName = connectedName ?? "蓝牙钥匙"
            return
        }

        if central == nil {
            guard allowCreateCentral || CBManager.authorization == .allowedAlways else {
                isBluetoothKeyConnected = false
                bluetoothKeyConnectedName = nil
                return
            }
            ensureCentral()
        }

        guard let central, central.state == .poweredOn else {
            isBluetoothKeyConnected = false
            bluetoothKeyConnectedName = nil
            return
        }

        let ble1Mac = target?.bluetoothMac ?? ""
        let ble2Mac = target?.hmiBluetoothMac ?? ""
        let vin = target?.vinNo ?? ""
        let vinSuffix = String(vin.suffix(6)).uppercased()

        let sysConnected = central.retrieveConnectedPeripherals(withServices: [
            Self.ble1ServiceUUID, Self.ble2ServiceUUID, Self.hidServiceUUID
        ])
        for p in sysConnected {
            let name = (p.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let upper = name.uppercased()
            // 排除外接第三方蓝牙 BMS 保护板，避免误判为车机蓝牙钥匙
            if upper.hasPrefix("ANT") || upper.hasPrefix("JK") || upper.hasPrefix("JBD") || upper.contains("XIAOXIANG") {
                continue
            }
            let role = classifyRole(
                name: name,
                serviceUuids: [Self.hidServiceUUID],
                mfgData: Data(),
                ble1Mac: ble1Mac,
                ble2Mac: ble2Mac,
                vin: vin
            )
            let matched = role > 0
                || upper.contains("ZEEHO")
                || upper.contains("CFMOTO")
                || (!vinSuffix.isEmpty && vinSuffix.count == 6 && upper.contains(vinSuffix))
            if matched {
                isBluetoothKeyConnected = true
                bluetoothKeyConnectedName = name.isEmpty ? "蓝牙钥匙" : name
                return
            }
        }

        isBluetoothKeyConnected = false
        bluetoothKeyConnectedName = nil
    }

    private func connectTransientForRssi(_ peripheral: CBPeripheral, timeoutSeconds: Double = 2.5) async -> Bool {
        guard let central else { return false }
        if peripheral.state == .connected { return true }
        return await withCheckedContinuation { cont in
            self.connectContinuation = cont
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                if let pending = self?.connectContinuation {
                    self?.connectContinuation = nil
                    pending.resume(returning: false)
                }
            }
        }
    }

    private func readPeripheralRssiOnce(_ peripheral: CBPeripheral, timeoutSeconds: Double = 1.2) async -> Int? {
        guard peripheral.state == .connected else { return nil }
        return await withCheckedContinuation { cont in
            self.rssiReadContinuation = cont
            peripheral.delegate = self
            peripheral.readRSSI()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                if let pending = self?.rssiReadContinuation {
                    self?.rssiReadContinuation = nil
                    pending.resume(returning: nil)
                }
            }
        }
    }

    /// 现场标定蓝牙解锁距离：采集当前站位下的实时 BLE1/BLE2 RSSI 样本（同时兼容已连接 readRSSI、车机 0x18 RSSI 帧及广播扫描）
    func measureLiveRssiForCalibration(vehicle: Vehicle) async -> (avgRssi: Int?, ble1Rssi: Int?, ble2Rssi: Int?, samples: Int, detail: String) {
        ensureCentral()
        if central?.state == .unknown {
            for _ in 0..<20 {
                if central?.state != .unknown { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard let central, central.state == .poweredOn else {
            return (nil, nil, nil, 0, "系统蓝牙未开启或未授权，请先开启蓝牙后重试")
        }

        scanVehicleHintMac1 = vehicle.bluetoothMac ?? ""
        scanVehicleHintMac2 = vehicle.hmiBluetoothMac ?? ""
        scanVehicleHintVin = vehicle.vinNo

        isCalibratingDistance = true
        calibrationCollector.removeAll()
        calibrationLiveRssi = nil
        calibrationBle1Rssi = nil
        calibrationBle2Rssi = nil
        calibrationSamplesCount = 0

        defer {
            central.stopScan()
            isCalibratingDistance = false
        }

        // 启动实时广播 RSSI 采样（允许重复上报以获得连续实时信号）
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])

        var transientPeripheral: CBPeripheral?
        var readTarget: CBPeripheral? = (activePeripheral?.state == .connected) ? activePeripheral : nil

        if readTarget == nil {
            let sysConnected = central.retrieveConnectedPeripherals(withServices: [
                Self.ble1ServiceUUID, Self.ble2ServiceUUID, Self.hidServiceUUID
            ])
            let vinSuffix = String(vehicle.vinNo.suffix(6)).uppercased()
            if let matched = sysConnected.first(where: { p in
                let upper = (p.name ?? "").uppercased()
                if upper.hasPrefix("ANT") || upper.hasPrefix("JK") || upper.hasPrefix("JBD") { return false }
                let role = classifyRole(
                    name: p.name ?? "",
                    serviceUuids: [Self.hidServiceUUID],
                    mfgData: Data(),
                    ble1Mac: scanVehicleHintMac1,
                    ble2Mac: scanVehicleHintMac2,
                    vin: scanVehicleHintVin
                )
                return role > 0 || upper.contains("ZEEHO") || upper.contains("CFMOTO") || (!vinSuffix.isEmpty && upper.contains(vinSuffix))
            }) {
                // 系统已连 HID 外设：建立短暂 App 层连接以读取精确实时 RSSI
                let connected = await connectTransientForRssi(matched, timeoutSeconds: 2.5)
                if connected {
                    readTarget = matched
                    transientPeripheral = matched
                }
            }
        }

        for _ in 0..<7 {
            if let target = readTarget, let val = await readPeripheralRssiOnce(target, timeoutSeconds: 0.9) {
                let role = classifyRole(
                    name: target.name ?? "",
                    serviceUuids: [],
                    mfgData: Data(),
                    ble1Mac: scanVehicleHintMac1,
                    ble2Mac: scanVehicleHintMac2,
                    vin: scanVehicleHintVin
                )
                recordCalibrationSample(role: role == 0 ? 1 : role, rssi: val)
            }
            try? await Task.sleep(nanoseconds: 420_000_000)
        }

        if let transient = transientPeripheral, transient.identifier != activePeripheral?.identifier {
            central.cancelPeripheralConnection(transient)
        }
        refreshBluetoothKeyConnectionStatus(vehicle: vehicle)

        guard !calibrationCollector.isEmpty else {
            return (nil, nil, nil, 0, "未检测到车辆蓝牙信号，请确认车辆未断电且手机蓝牙已连接车机后站在目标位置重试")
        }

        func medianInt(_ arr: [Int]) -> Int? {
            guard !arr.isEmpty else { return nil }
            let sorted = arr.sorted()
            return sorted[sorted.count / 2]
        }

        let allVals = calibrationCollector.map(\.rssi)
        let b1Vals = calibrationCollector.filter { $0.role == 1 }.map(\.rssi)
        let b2Vals = calibrationCollector.filter { $0.role == 2 }.map(\.rssi)
        let avg = medianInt(allVals)
        let b1 = medianInt(b1Vals)
        let b2 = medianInt(b2Vals)
        let meters = avg.map { Self.estimateDistanceMeters(fromRssi: $0) } ?? 0
        let msg = "标定采样完成（共 \(allVals.count) 组样本，中位信号 \(avg ?? -70) dBm，约 \(String(format: "%.1f", meters)) 米）"
        DiagnosticsStore.log("BLE3", msg, level: .ok)
        return (avg, b1, b2, allVals.count, msg)
    }

    private func recordCalibrationSample(role: Int, rssi: Int) {
        guard rssi < 0 && rssi > -115 else { return }
        calibrationCollector.append((role: role, rssi: rssi))
        calibrationLiveRssi = rssi
        if role == 1 { calibrationBle1Rssi = rssi }
        else if role == 2 { calibrationBle2Rssi = rssi }
        calibrationSamplesCount = calibrationCollector.count
    }

    // MARK: - 扫描与候选分级

    func startScan(vehicle: Vehicle? = nil) {
        ensureCentral()
        candidates.removeAll()
        discoveredMfgData.removeAll()
        discoveredAdvServices.removeAll()
        if let v = vehicle {
            scanVehicleHintMac1 = v.bluetoothMac ?? ""
            scanVehicleHintMac2 = v.hmiBluetoothMac ?? ""
            scanVehicleHintVin = v.vinNo
        }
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
            let role = classifyRole(
                name: name,
                serviceUuids: [Self.hidServiceUUID],
                mfgData: Data(),
                ble1Mac: scanVehicleHintMac1,
                ble2Mac: scanVehicleHintMac2,
                vin: scanVehicleHintVin
            )
            let upper = name.uppercased()
            guard role > 0 || upper.contains("ZEEHO") || upper.contains("CFMOTO") || upper.contains("HMI") else { continue }
            peripherals[p.identifier] = p
            let item = CandidateBikePeripheral(
                id: p.identifier,
                name: name.isEmpty ? "已连车机-\(p.identifier.uuidString.prefix(6))" : name,
                rssi: -52,
                hasB354: role != 2,
                hasB555: role == 2,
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
        pendingCharDiscoveryCount = 0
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

        // 确保拿到最新 encryptInfo、bluetoothAddress、hmiBluetoothAddress 与 broadcastType
        var activeVehicle = vehicle
        if (activeVehicle.bleEncryptValue ?? "").isEmpty
            || (activeVehicle.bleAesKey ?? "").isEmpty
            || (activeVehicle.bluetoothMac ?? "").isEmpty
            || (activeVehicle.hmiBluetoothMac ?? "").isEmpty {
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

        let ble1Mac = activeVehicle.bluetoothMac ?? ""
        let ble2Mac = activeVehicle.hmiBluetoothMac ?? ""
        let needDualBle = activeVehicle.inductiveUnlock3Flag || !ble2Mac.isEmpty
        let phoneHex = phoneIdentityBytes.hexString.lowercased()
        // 100% 对齐原版 InductiveKeyManager.java / IosDeviceHostPort.kt：broadcastType == 1 才是已处于 HID 广播！
        let cloudAlreadyHid = (activeVehicle.broadcastType == 1)

        DiagnosticsStore.log(
            "BLE3",
            "开始双蓝牙配对：dual=\(needDualBle) broadcastType=\(activeVehicle.broadcastType.map(String.init) ?? "nil") ble1Mac=\(ble1Mac.suffix(5)) ble2Mac=\(ble2Mac.suffix(5))",
            level: .info
        )

        pairingProgress = InductivePairingProgress(
            isRunning: true,
            currentStep: 1,
            stepTitle: "步骤 1/6 · 开启云端无感配置",
            detailText: "正在同步云端 airLock 开关并全量扫描 ZEEHOK1 (T-Box) 与 ZEEHOK2 (HMI 仪表)…",
            ble1Summary: "扫描中…",
            ble2Summary: needDualBle ? "等待中…" : "2.0 无需",
            cloudSummary: "开启中…",
            succeeded: false
        )

        // 步骤 1：开启云端 airLock/setting 并执行 5.0s 双通道全量扫描（同时匹配名称/MAC 厂商数据/B354/B555/1812）
        await ZeehoCloudClient.shared.enableInductiveUnlockCloudSetting(vin: activeVehicle.vinNo, token: token, userId: userId)
        let (ble1List, ble2List) = await collectDualRolePeripherals(
            vin: activeVehicle.vinNo,
            ble1Mac: ble1Mac,
            ble2Mac: ble2Mac,
            scanSeconds: 5.0
        )

        let combinedBle1 = dedupePeripherals(ble1List + ble2List)
        guard !combinedBle1.isEmpty else {
            pairingProgress.isRunning = false
            pairingProgress.stepTitle = "未发现 BLE1 (ZEEHOK1)"
            pairingProgress.detailText = "未扫到车机主蓝牙 ZEEHOK1。请点亮车辆仪表、贴近车头，并确保其他控车 App 已完全上滑退出后台（避免抢占单连接）后重试。"
            pairingProgress.ble1Summary = "未发现"
            return
        }

        // 步骤 2 & 3：连接 BLE1 -> 0x5A~0x5D 认证 -> 0x77 绑定 8B 身份 -> 0x78 切 HID -> 顺序读写 0x1812 唤起 iOS 系统配对弹窗 -> 0x7F 核验
        pairingProgress.currentStep = 2
        pairingProgress.stepTitle = "步骤 2/6 · 认证并登记 BLE1 (ZEEHOK1)"
        var matchedBle1: CBPeripheral?
        var ble1DisplayName = ""

        for cand in combinedBle1.prefix(4) {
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
        let bindAck = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.bindKey, payload: bindPayload, expectedAck: BikeFrameCodec.Cmd.bindKeyAck, timeoutSec: 6.0)
        guard bindAck != nil else {
            disconnect()
            pairingProgress.isRunning = false
            pairingProgress.stepTitle = "BLE1 钥匙写入超时 (0x77)"
            pairingProgress.detailText = "车机未响应 0x77 登记指令，请保持仪表常亮后重试。"
            pairingProgress.ble1Summary = "0x77 超时"
            return
        }

        // 若云端未标记已 HID，先发送 0x78 切换 HID 广播
        var sentBle1SwitchHid = false
        if !cloudAlreadyHid {
            try? await Task.sleep(nanoseconds: 400_000_000)
            let hidPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
            let f8 = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.switchHID, payload: hidPayload, expectedAck: BikeFrameCodec.Cmd.switchHIDAck, timeoutSec: 3.5)
            sentBle1SwitchHid = true
            DiagnosticsStore.log("BLE3", "BLE1 0x78 切 HID 回包：\(f8.map { $0.payload.hexString.isEmpty ? "empty" : $0.payload.hexString } ?? "timeout")")
        }

        // 步骤 3：顺序读取/订阅 0x1812 HID 加密特征，触发 iOS 系统原生「蓝牙配对请求」弹窗！
        pairingProgress.currentStep = 3
        pairingProgress.stepTitle = "步骤 3/6 · 唤起 BLE1 系统蓝牙配对弹窗"
        pairingProgress.detailText = "正在访问 ZEEHOK1 的 HID(0x1812) 安全特征以建立系统级无感解锁密钥，请在弹出的 iOS「蓝牙配对请求」中点击【配对】！"

        var (ble1HidOk, ble1HidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
        if !ble1HidOk && ble1HidDetail.hasPrefix("no_hid_1812") {
            // 若当前 GATT 表里还没刷出 0x1812：还没发过 0x78 的先补发 0x78，然后断开等 1.6s 重连刷新 GATT 表！
            if !sentBle1SwitchHid, controlWriteChar != nil {
                let hidPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
                let f8 = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.switchHID, payload: hidPayload, expectedAck: BikeFrameCodec.Cmd.switchHIDAck, timeoutSec: 3.0)
                DiagnosticsStore.log("BLE3", "BLE1 补发 0x78 回包：\(f8.map { $0.payload.hexString.isEmpty ? "empty" : $0.payload.hexString } ?? "timeout")")
            }
            disconnect()
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if await connectAndDiscoverAsync(peripheral: ble1Peripheral) {
                (ble1HidOk, ble1HidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
                if controlWriteChar != nil {
                    _ = await performChallengeAuthAsync(encryptHex: encryptHex, aesKey: aesKey)
                }
            }
        }
        let q1Status = await queryPairStatus0x7FAsync(role: 1)
        pairingProgress.ble1Summary = "\(ble1DisplayName) · 认证✓ · 0x77✓ · 系统HID\(ble1HidOk ? "✓" : "(\(ble1HidDetail))") · 0x7F:\(q1Status)"
        DiagnosticsStore.log("BLE3", "BLE1 完成：\(pairingProgress.ble1Summary)", level: ble1HidOk ? .ok : .warn)

        // 步骤 4：AE3 Pro 第二路 BLE2 (ZEEHOK2 / HMI 仪表) 独立认证 + 0x77 + 第二次系统 0x1812 HID 配对弹窗！
        var ble2PairedOk = !needDualBle
        if needDualBle {
            disconnect()
            // 留足 1.8s 让 iOS CoreBluetooth SMP 栈从 BLE1 系统配对弹窗完全收敛、释放连接槽，避免静默拒绝第二路系统配对请求
            pairingProgress.currentStep = 4
            pairingProgress.stepTitle = "步骤 4/6 · 准备唤醒第二路 BLE2 (ZEEHOK2)"
            pairingProgress.detailText = "BLE1 已完成，正在释放蓝牙通道并重新扫描仪表蓝牙 ZEEHOK2，请保持仪表屏幕常亮…"
            try? await Task.sleep(nanoseconds: 1_800_000_000)

            let (_, freshBle2) = await collectDualRolePeripherals(
                vin: activeVehicle.vinNo,
                ble1Mac: ble1Mac,
                ble2Mac: ble2Mac,
                scanSeconds: 5.0
            )
            // 优先使用刚刚全新扫描到的外设句柄（freshBle2），避免复用步骤 1 缓存的陈旧外设对象
            let mergedBle2 = dedupePeripherals(freshBle2 + ble2List).filter { $0.identifier != ble1Peripheral.identifier }

            if mergedBle2.isEmpty {
                pairingProgress.ble2Summary = "未扫到 ZEEHOK2（请确认仪表已亮屏且在车旁，也可在下方手动扫描选择仪表蓝牙）"
                DiagnosticsStore.log("BLE3", "未发现第二路 ZEEHOK2（ble2Mac=\(ble2Mac)）", level: .warn)
            } else {
                for cand2 in mergedBle2.prefix(3) {
                    let cname2 = cand2.name ?? "ZEEHOK2"
                    pairingProgress.detailText = "正在连接第二路 \(cname2) 并唤醒 iOS 第二次「蓝牙配对请求」弹窗，请在弹窗点击【配对】…"
                    stopScan()
                    disconnect()
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if !(await connectAndDiscoverAsync(peripheral: cand2)) {
                        disconnect()
                        continue
                    }
                    UserDefaults.standard.set(cand2.identifier.uuidString, forKey: savedBle2Prefix + activeVehicle.vinNo)

                    var b2Auth = false
                    var b2Bind = false
                    var b2SentHid = false
                    var b2Query = "skip"
                    if controlWriteChar != nil {
                        b2Auth = await performChallengeAuthAsync(encryptHex: encryptHex, aesKey: aesKey)
                        if b2Auth {
                            let ack2 = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.bindKey, payload: bindPayload, expectedAck: BikeFrameCodec.Cmd.bindKeyAck, timeoutSec: 5.5)
                            b2Bind = (ack2 != nil)
                            if !cloudAlreadyHid {
                                try? await Task.sleep(nanoseconds: 350_000_000)
                                let hidPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
                                _ = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.switchHID, payload: hidPayload, expectedAck: BikeFrameCodec.Cmd.switchHIDAck, timeoutSec: 3.0)
                                b2SentHid = true
                            }
                        }
                    }

                    // 顺序读写/订阅 0x1812 唤醒系统配对窗；若首次因刚切通道 SMP 繁忙或未刷出 1812 而失败，则干净重连再唤醒一次（对齐手动单独配对路径）
                    var (b2HidOk, b2HidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
                    if !b2HidOk {
                        DiagnosticsStore.log("BLE3", "BLE2(\(cname2)) 首次系统配对未完成(\(b2HidDetail))，1.8s 后干净重连重试唤醒…", level: .warn)
                        if !b2SentHid, b2Auth, controlWriteChar != nil {
                            let hidPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
                            _ = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.switchHID, payload: hidPayload, expectedAck: BikeFrameCodec.Cmd.switchHIDAck, timeoutSec: 3.0)
                        }
                        disconnect()
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        if await connectAndDiscoverAsync(peripheral: cand2) {
                            (b2HidOk, b2HidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
                            if b2HidOk, controlWriteChar != nil {
                                b2Auth = await performChallengeAuthAsync(encryptHex: encryptHex, aesKey: aesKey)
                                if b2Auth && !b2Bind {
                                    b2Bind = (await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.bindKey, payload: bindPayload, expectedAck: BikeFrameCodec.Cmd.bindKeyAck, timeoutSec: 5.0)) != nil
                                }
                            }
                        }
                    }
                    if b2Auth {
                        b2Query = await queryPairStatus0x7FAsync(role: 2)
                    }
                    ble2PairedOk = b2HidOk || b2Bind
                    pairingProgress.ble2Summary = "\(cname2) · \(controlWriteChar != nil ? "0x77\(b2Bind ? "✓" : "×") · " : "纯HID · ")系统HID\(b2HidOk ? "✓" : "(\(b2HidDetail))")\(b2Query == "skip" ? "" : " · 0x7F:\(b2Query)")"
                    DiagnosticsStore.log("BLE3", "BLE2 完成：\(pairingProgress.ble2Summary)", level: b2HidOk ? .ok : .warn)
                    if b2HidOk {
                        break
                    }
                }
            }
        }

        // 步骤 5：云端 3.0 白名单备案
        pairingProgress.currentStep = 5
        pairingProgress.stepTitle = "步骤 5/6 · 云端 3.0 钥匙白名单备案"
        pairingProgress.detailText = "正在向极核云端提交 airLock/save (type=\(needDualBle ? "3.0" : "2.0")) 白名单备案…"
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
            : "请核对上方 BLE1 / BLE2 状态与系统「设置 → 蓝牙」中的配对记录。如某一路未弹出配对框，请先在系统蓝牙忽略旧设备，或直接在下方扫描列表中点击对应通道单独配对。"
    }

    /// 手动针对用户选定的单个通道执行认证 + 0x77 + 0x78 + 系统 0x1812 HID 配对（解决特殊命名 ZEEHOK2/HMI 手动补配）
    func pairSingleCandidateManually(
        candidate: CandidateBikePeripheral,
        vehicle: Vehicle,
        token: String,
        userId: String?
    ) async {
        guard !pairingProgress.isRunning else { return }
        guard let peripheral = peripherals[candidate.id] else {
            statusMessage = "该外设句柄已失效，请重新扫描"
            return
        }
        guard let encryptHex = vehicle.bleEncryptValue, !encryptHex.isEmpty,
              let aesKey = vehicle.bleAesKey, !aesKey.isEmpty else {
            statusMessage = "缺少车辆云端蓝牙密钥，请先下拉刷新首页"
            return
        }

        pairingProgress.isRunning = true
        pairingProgress.stepTitle = "正在手动配对 \(candidate.name)…"
        pairingProgress.detailText = "正在连接 \(candidate.name) 并发现全部服务（含 0x1812 HID）…"
        defer { pairingProgress.isRunning = false }

        stopScan()
        disconnect()
        guard await connectAndDiscoverAsync(peripheral: peripheral) else {
            pairingProgress.stepTitle = "连接 \(candidate.name) 失败"
            pairingProgress.detailText = "请靠近车辆并确保仪表屏幕点亮。"
            return
        }

        let role: UInt64 = candidate.isBle2Hmi ? 2 : 1
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: (role == 2 ? savedBle2Prefix : savedBle1Prefix) + vehicle.vinNo)

        var authOk = false
        var bindOk = false
        if controlWriteChar != nil {
            authOk = await performChallengeAuthAsync(encryptHex: encryptHex, aesKey: aesKey)
            if authOk {
                let bindPayload = BikeFrameCodec.encodeBytesField(number: 1, value: phoneIdentityBytes)
                bindOk = (await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.bindKey, payload: bindPayload, expectedAck: BikeFrameCodec.Cmd.bindKeyAck, timeoutSec: 5.5)) != nil
                if vehicle.broadcastType != 1 {
                    let hidPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
                    _ = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.switchHID, payload: hidPayload, expectedAck: BikeFrameCodec.Cmd.switchHIDAck, timeoutSec: 3.0)
                }
            }
        }

        var (hidOk, hidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
        if !hidOk && hidDetail.hasPrefix("no_hid_1812") {
            if authOk, controlWriteChar != nil {
                let hidPayload = BikeFrameCodec.encodeVarintField(number: 1, value: 2)
                _ = await sendAndWaitFrameAsync(command: BikeFrameCodec.Cmd.switchHID, payload: hidPayload, expectedAck: BikeFrameCodec.Cmd.switchHIDAck, timeoutSec: 3.0)
            }
            disconnect()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if await connectAndDiscoverAsync(peripheral: peripheral) {
                (hidOk, hidDetail) = await triggerSystemHidBondingAsync(timeoutSec: 20.0)
            }
        }

        let qStatus = authOk ? await queryPairStatus0x7FAsync(role: role) : "skip"
        let summary = "\(candidate.name) · \(controlWriteChar != nil ? "认证\(authOk ? "✓" : "×") · 0x77\(bindOk ? "✓" : "×") · " : "纯HID · ")系统HID\(hidOk ? "✓" : "(\(hidDetail))") · 0x7F:\(qStatus)"
        if role == 2 {
            pairingProgress.ble2Summary = summary
        } else {
            pairingProgress.ble1Summary = summary
        }
        pairingProgress.stepTitle = hidOk ? "\(candidate.name) 配对成功 ✓" : "\(candidate.name) 配对已结束"
        pairingProgress.detailText = summary
        DiagnosticsStore.log("BLE3", "手动配对通道 \(role) 完成：\(summary)", level: hidOk ? .ok : .warn)

        // 若尚未云端备案，顺手同步一次云端白名单
        if bindOk || hidOk {
            do {
                try await ZeehoCloudClient.shared.saveInductiveUnlockCloud(
                    vin: vehicle.vinNo,
                    phoneIdentityHex: phoneIdentityBytes.hexString.lowercased(),
                    isGen3: vehicle.inductiveUnlock3Flag || !(vehicle.hmiBluetoothMac ?? "").isEmpty,
                    token: token,
                    userId: userId
                )
                pairingProgress.cloudSummary = "云端备案成功 ✓"
            } catch {
                pairingProgress.cloudSummary = "云端备案异常：\(error.localizedDescription)"
            }
        }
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
            let (ble1List, _) = await collectDualRolePeripherals(
                vin: vehicle.vinNo,
                ble1Mac: vehicle.bluetoothMac ?? "",
                ble2Mac: vehicle.hmiBluetoothMac ?? "",
                scanSeconds: 3.5
            )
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

        // 严格对齐原版协议顺序与载荷：先发 0x72 (08 01) 等待 0xF2/0xF3，再发 0x7C (08 01) 等待 0xFC，避免空包 0x7C 或单指令队列碰撞
        let enablePayload = BikeFrameCodec.encodeVarintField(number: 1, value: 1)
        let dashAck = await sendAndWaitFrameAsync(
            command: BikeFrameCodec.Cmd.openVirtualGauge,
            payload: enablePayload,
            expectedAck: BikeFrameCodec.Cmd.defaultAck,
            timeoutSec: 2.5
        )
        let periodAck = await sendAndWaitFrameAsync(
            command: BikeFrameCodec.Cmd.telemetryStart,
            payload: enablePayload,
            expectedAck: BikeFrameCodec.Cmd.telemetryAck,
            timeoutSec: 2.5
        )
        isGaugeStreaming = true
        updateGpsTrackingState(forceActive: true)
        statusMessage = "孪生仪表实时流已开启（\(connectedName ?? "ZEEHOK1")）"
        DiagnosticsStore.log(
            "GAUGE",
            "蓝牙孪生仪表已启动：0x72=\(dashAck != nil ? "ack" : "soft") · 0x7C=\(periodAck != nil ? "ack" : "soft")",
            level: .ok
        )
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

        let (_, ble2List) = await collectDualRolePeripherals(
            vin: vehicle.vinNo,
            ble1Mac: vehicle.bluetoothMac ?? "",
            ble2Mac: vehicle.hmiBluetoothMac ?? "",
            scanSeconds: 4.0
        )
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

    // MARK: - 内部异步蓝牙原语与双蓝牙精准分类（1:1 对齐 IosDeviceHostPort.kt）

    private static func macToBytes(_ mac: String) -> Data? {
        let clean = mac.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 12 else { return nil }
        return Data(hexString: clean)
    }

    private static func containsSubdata(_ haystack: Data, _ needle: Data) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        return haystack.range(of: needle) != nil
    }

    private func classifyRole(
        name: String,
        serviceUuids: [CBUUID],
        mfgData: Data,
        ble1Mac: String,
        ble2Mac: String,
        vin: String
    ) -> Int {
        let upper = name.uppercased().replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        if upper.hasPrefix("ZEEHOK2") || upper.contains("HMI") { return 2 }
        if upper.hasPrefix("ZEEHOK1") { return 1 }

        if let m2 = Self.macToBytes(ble2Mac), !mfgData.isEmpty {
            if Self.containsSubdata(mfgData, m2) || Self.containsSubdata(mfgData, Data(m2.reversed())) { return 2 }
        }
        if let m1 = Self.macToBytes(ble1Mac), !mfgData.isEmpty {
            if Self.containsSubdata(mfgData, m1) || Self.containsSubdata(mfgData, Data(m1.reversed())) { return 1 }
        }

        let clean2 = ble2Mac.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "").uppercased()
        if clean2.count == 12, (upper.contains(String(clean2.suffix(6))) || upper.contains(String(clean2.suffix(4)))) { return 2 }

        let clean1 = ble1Mac.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "").uppercased()
        if clean1.count == 12, (upper.contains(String(clean1.suffix(6))) || upper.contains(String(clean1.suffix(4)))) { return 1 }

        let hasB555 = serviceUuids.contains(where: { $0.uuidString.uppercased().contains("B555") })
        let hasB354 = serviceUuids.contains(where: { $0.uuidString.uppercased().contains("B354") })
        if hasB555 && !hasB354 { return 2 }

        let vinSuffix = String(vin.suffix(6)).uppercased()
        if hasB354 || (vinSuffix.count == 6 && upper.contains(vinSuffix)) || upper.contains("ZEEHO") || upper.contains("CFMOTO") || upper.contains("TBOX") {
            return 1
        }
        return 0
    }

    private func dedupePeripherals(_ list: [CBPeripheral]) -> [CBPeripheral] {
        var seen = Set<UUID>()
        return list.filter { seen.insert($0.identifier).inserted }
    }

    private func collectDualRolePeripherals(
        vin: String,
        ble1Mac: String,
        ble2Mac: String,
        scanSeconds: Double
    ) async -> (ble1: [CBPeripheral], ble2: [CBPeripheral]) {
        guard let central, central.state == .poweredOn else { return ([], []) }
        scanVehicleHintMac1 = ble1Mac
        scanVehicleHintMac2 = ble2Mac
        scanVehicleHintVin = vin
        candidates.removeAll()
        discoveredMfgData.removeAll()
        discoveredAdvServices.removeAll()

        var ble1Pool: [UUID: CBPeripheral] = [:]
        var ble2Pool: [UUID: CBPeripheral] = [:]

        func insert(_ p: CBPeripheral, role: Int) {
            peripherals[p.identifier] = p
            if role == 2 {
                ble2Pool[p.identifier] = p
            } else if role == 1 {
                ble1Pool[p.identifier] = p
            }
        }

        // 1. 优先找回已被 iOS 系统连接托管的 B354 / B555 / HID 1812 外设（已配对的 HID 设备不再广播！）
        for p in central.retrieveConnectedPeripherals(withServices: [Self.ble1ServiceUUID]) {
            let r = classifyRole(name: p.name ?? "", serviceUuids: [Self.ble1ServiceUUID], mfgData: Data(), ble1Mac: ble1Mac, ble2Mac: ble2Mac, vin: vin)
            insert(p, role: r == 2 ? 2 : 1)
        }
        for p in central.retrieveConnectedPeripherals(withServices: [Self.ble2ServiceUUID]) {
            let r = classifyRole(name: p.name ?? "", serviceUuids: [Self.ble2ServiceUUID], mfgData: Data(), ble1Mac: ble1Mac, ble2Mac: ble2Mac, vin: vin)
            insert(p, role: r == 1 ? 1 : 2)
        }
        for p in central.retrieveConnectedPeripherals(withServices: [Self.hidServiceUUID]) {
            let r = classifyRole(name: p.name ?? "", serviceUuids: [Self.hidServiceUUID], mfgData: Data(), ble1Mac: ble1Mac, ble2Mac: ble2Mac, vin: vin)
            if r == 1 || r == 2 { insert(p, role: r) }
        }

        // 2. 找回历史记忆 UUID
        if let s1 = UserDefaults.standard.string(forKey: savedBle1Prefix + vin), let u1 = UUID(uuidString: s1),
           let p1 = central.retrievePeripherals(withIdentifiers: [u1]).first {
            insert(p1, role: 1)
        }
        if let s2 = UserDefaults.standard.string(forKey: savedBle2Prefix + vin), let u2 = UUID(uuidString: s2),
           let p2 = central.retrievePeripherals(withIdentifiers: [u2]).first {
            insert(p2, role: 2)
        }

        // 3. 实时全量广播扫描（确保能同时抓到 ZEEHOK1 与 ZEEHOK2，以及带 MAC 厂商数据的仪表广播）
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        try? await Task.sleep(nanoseconds: UInt64(scanSeconds * 1_000_000_000))
        central.stopScan()

        for cand in candidates {
            guard let p = peripherals[cand.id] else { continue }
            let svcs = discoveredAdvServices[cand.id] ?? []
            let mfg = discoveredMfgData[cand.id] ?? Data()
            let r = classifyRole(name: cand.name, serviceUuids: svcs, mfgData: mfg, ble1Mac: ble1Mac, ble2Mac: ble2Mac, vin: vin)
            if r == 2 || cand.isBle2Hmi {
                insert(p, role: 2)
            } else if r == 1 {
                insert(p, role: 1)
            }
        }

        let b1 = Array(ble1Pool.values).sorted {
            let l = ($0.name ?? "").uppercased().hasPrefix("ZEEHOK1") ? 1 : 0
            let r = ($1.name ?? "").uppercased().hasPrefix("ZEEHOK1") ? 1 : 0
            return l > r
        }
        let b2 = Array(ble2Pool.values).sorted {
            let l = ($0.name ?? "").uppercased().hasPrefix("ZEEHOK2") ? 1 : 0
            let r = ($1.name ?? "").uppercased().hasPrefix("ZEEHOK2") ? 1 : 0
            return l > r
        }

        let b1Names = b1.map { $0.name ?? $0.identifier.uuidString.prefix(6).description }.joined(separator: ",")
        let b2Names = b2.map { $0.name ?? $0.identifier.uuidString.prefix(6).description }.joined(separator: ",")
        DiagnosticsStore.log("BLE3", "双蓝牙扫描完成：BLE1=\(b1.count)[\(b1Names)] · BLE2=\(b2.count)[\(b2Names)]", level: .info)
        return (b1, b2)
    }

    private func connectAndDiscoverAsync(peripheral: CBPeripheral) async -> Bool {
        guard let central else { return false }
        resumeAllContinuationsOnAbort()
        activePeripheral = peripheral
        peripheral.delegate = self
        controlWriteChar = nil
        controlNotifyChar = nil
        discoveredServices.removeAll()
        pendingCharDiscoveryCount = 0
        hidCharacteristics.removeAll()
        parser.clear()
        isAuthenticated = false

        let physConnected: Bool = await withCheckedContinuation { cont in
            self.connectContinuation = cont
            central.connect(peripheral, options: nil)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if let pending = self?.connectContinuation {
                    self?.connectContinuation = nil
                    pending.resume(returning: false)
                }
            }
        }
        guard physConnected else { return false }

        // 等待所有服务与全部特征（包括 0x1812 HID）发现完毕，再开启 B357 通知！
        let servicesReady: Bool = await withCheckedContinuation { cont in
            self.serviceReadyContinuation = cont
            peripheral.discoverServices(nil)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 7_000_000_000)
                if let pending = self?.serviceReadyContinuation {
                    self?.serviceReadyContinuation = nil
                    pending.resume(returning: !(self?.discoveredServices.isEmpty ?? true))
                }
            }
        }
        if servicesReady, controlNotifyChar != nil {
            // 等待车机 CCCD 通知状态稳定（对齐 IosDeviceHostPort.kt delay(120L)）
            try? await Task.sleep(nanoseconds: 120_000_000)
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
            timeoutSec: 6.5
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
            timeoutSec: 6.5
        ) else {
            return false
        }
        let code = BikeFrameCodec.parseResultVarint(payload: resultFrame.payload)
        isAuthenticated = (code == 0)
        return isAuthenticated
    }

    /// 100% 对齐原版 InductiveKeyManager.java / IosDeviceHostPort.kt：
    /// 0xFF 载荷中 field 1 = retRole (1/2)，field 2 = result（Proto3 省略 0 即代表 confirmed！）
    private func queryPairStatus0x7FAsync(role: UInt64) async -> String {
        guard controlWriteChar != nil, isAuthenticated else { return "skip" }
        var pb = BikeFrameCodec.encodeVarintField(number: 1, value: role)
        pb.append(BikeFrameCodec.encodeBytesField(number: 2, value: phoneIdentityBytes))
        guard let ack = await sendAndWaitFrameAsync(
            command: BikeFrameCodec.Cmd.pairStatusQuery,
            payload: pb,
            expectedAck: BikeFrameCodec.Cmd.pairStatusAck,
            timeoutSec: 4.0
        ) else {
            return "timeout"
        }
        let fields = BikeFrameCodec.decodeFields(ack.payload)
        let retRole = fields.first(where: { $0.number == 1 && $0.wireType == 0 })?.varint
        let resultField = fields.first(where: { $0.number == 2 && $0.wireType == 0 })?.varint
        let code: Int64
        if let res = resultField {
            code = Int64(bitPattern: res)
        } else if retRole == role || ack.payload.isEmpty {
            code = 0 // Proto3 默认值 0 被省略 -> confirmed
        } else {
            code = -1
        }
        switch code {
        case 0: return "confirmed"
        case 1: return "not_registered"
        case 2: return "sync_failed"
        default: return "code_\(code)"
        }
    }

    private func readCharacteristicAsync(_ char: CBCharacteristic, timeoutSec: Double) async -> (Data?, String) {
        guard let p = activePeripheral else { return (nil, "disconnected") }
        guard char.properties.contains(.read) else { return (nil, "not_readable") }
        return await withCheckedContinuation { cont in
            self.pendingReadCharUUID = char.uuid
            self.readContinuation = cont
            p.readValue(for: char)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSec * 1_000_000_000))
                if self?.pendingReadCharUUID == char.uuid, let pending = self?.readContinuation {
                    self?.pendingReadCharUUID = nil
                    self?.readContinuation = nil
                    pending.resume(returning: (nil, "read_timeout"))
                }
            }
        }
    }

    private func setNotifyAsync(_ char: CBCharacteristic, timeoutSec: Double) async -> (Bool, String) {
        guard let p = activePeripheral else { return (false, "disconnected") }
        guard char.properties.contains(.notify) || char.properties.contains(.indicate) else { return (false, "not_notifiable") }
        if char.isNotifying { return (true, "already_notifying") }
        return await withCheckedContinuation { cont in
            self.pendingNotifyCharUUID = char.uuid
            self.notifyContinuation = cont
            p.setNotifyValue(true, for: char)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSec * 1_000_000_000))
                if self?.pendingNotifyCharUUID == char.uuid, let pending = self?.notifyContinuation {
                    self?.pendingNotifyCharUUID = nil
                    self?.notifyContinuation = nil
                    pending.resume(returning: (char.isNotifying, char.isNotifying ? "notifying" : "notify_timeout"))
                }
            }
        }
    }

    /// 100% 对齐原版 IosBleTransport.kt：顺序读取 HID(0x1812) 加密特征（2A4B/2A4A/2A4D/2A4E）并订阅 2A4D CCCD，
    /// 主动触发 iOS 原生「蓝牙配对请求」弹窗并等待用户点击【配对】完成 LTK 交换！
    private func triggerSystemHidBondingAsync(timeoutSec: Double) async -> (Bool, String) {
        guard activePeripheral != nil else { return (false, "disconnected") }
        if hidCharacteristics.isEmpty {
            let svcs = discoveredServices.map { $0.uuid.uuidString.prefix(8) }.joined(separator: ",")
            return (false, "no_hid_1812(svcs=\(svcs))")
        }

        var notes: [String] = []
        var anyOk = false

        // 1. 按原版顺序优先读取 2A4B (Report Map) -> 2A4A (HID Info) -> 2A4D (Report) -> 2A4E (Protocol Mode)
        let preferredRead = [Self.hidReportMapUUID, Self.hidInfoUUID, Self.hidReportUUID, Self.hidProtocolModeUUID]
        var readableList: [CBCharacteristic] = []
        for u in preferredRead {
            if let ch = hidCharacteristics.first(where: { $0.uuid == u && $0.properties.contains(.read) }) {
                readableList.append(ch)
            }
        }
        for ch in hidCharacteristics where ch.properties.contains(.read) && !readableList.contains(where: { $0.uuid == ch.uuid }) {
            readableList.append(ch)
        }

        for ch in readableList.prefix(2) {
            let (data, err) = await readCharacteristicAsync(ch, timeoutSec: timeoutSec)
            let short = String(ch.uuid.uuidString.prefix(4))
            if let data {
                anyOk = true
                notes.append("r:\(short)=\(data.count)B")
                break
            } else {
                notes.append("r:\(short)=\(err)")
            }
        }

        // 2. 订阅 HID Report (2A4D) 通知：部分固件把加密认证门控挂在 2A4D 的 CCCD 写入上
        let notifyTarget = hidCharacteristics.first(where: { $0.uuid == Self.hidReportUUID && ($0.properties.contains(.notify) || $0.properties.contains(.indicate)) })
            ?? hidCharacteristics.first(where: { $0.properties.contains(.notify) || $0.properties.contains(.indicate) })
        if let notifyTarget {
            let (nOk, nErr) = await setNotifyAsync(notifyTarget, timeoutSec: timeoutSec)
            let short = String(notifyTarget.uuid.uuidString.prefix(4))
            if nOk { anyOk = true }
            notes.append("n:\(short)=\(nOk ? "ok" : nErr)")
        }

        let summary = notes.isEmpty ? "hid_empty" : notes.joined(separator: ",")
        return (anyOk, anyOk ? "hid_bonded(\(summary))" : "hid_failed(\(summary))")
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

    /// 按 ATT_MTU - 3 安全分包发送，优先使用 .withResponse（规避部分固件丢弃未分包长帧）
    private func sendRawFrame(_ frameData: Data) {
        guard let p = activePeripheral, let w = controlWriteChar else { return }
        let attChunk = max(20, p.maximumWriteValueLength(for: .withoutResponse))
        let writeType: CBCharacteristicWriteType = w.properties.contains(.write) ? .withResponse : .withoutResponse
        if frameData.count <= attChunk {
            p.writeValue(frameData, for: w, type: writeType)
            return
        }
        var offset = 0
        while offset < frameData.count {
            let end = min(frameData.count, offset + attChunk)
            let slice = frameData.subdata(in: offset..<end)
            p.writeValue(slice, for: w, type: writeType)
            offset = end
        }
    }

    private func resumeAllContinuationsOnAbort() {
        if let c = connectContinuation { connectContinuation = nil; c.resume(returning: false) }
        if let s = serviceReadyContinuation { serviceReadyContinuation = nil; s.resume(returning: false) }
        if let f = frameContinuation { awaitedCommand = nil; frameContinuation = nil; f.resume(returning: nil) }
        if let r = readContinuation { pendingReadCharUUID = nil; readContinuation = nil; r.resume(returning: (nil, "disconnected")) }
        if let n = notifyContinuation { pendingNotifyCharUUID = nil; notifyContinuation = nil; n.resume(returning: (false, "disconnected")) }
        if let rr = rssiReadContinuation { rssiReadContinuation = nil; rr.resume(returning: nil) }
    }

    private func updateGpsTrackingState(forceActive: Bool = false) {
        // 只要孪生仪表正在运行，始终保持 GPS 实测通道活跃（即使主表盘选「仅车机 BLE 表显速度」，GPS 实测卡片也实时可读以便对照）
        let shouldRun = forceActive || isGaugeStreaming
        if shouldRun {
            if locationManager == nil {
                let mgr = CLLocationManager()
                mgr.delegate = self
                mgr.desiredAccuracy = kCLLocationAccuracyBestForNavigation
                mgr.activityType = .automotiveNavigation
                mgr.distanceFilter = kCLDistanceFilterNone
                mgr.pausesLocationUpdatesAutomatically = false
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
                self.isBluetoothKeyConnected = false
                self.bluetoothKeyConnectedName = nil
                self.resumeAllContinuationsOnAbort()
            } else {
                self.refreshBluetoothKeyConnectionStatus()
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
        let mfgData = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data) ?? Data()
        let upper = name.uppercased()
        let hasB354 = services.contains(Self.ble1ServiceUUID) || services.contains(CBUUID(string: "B354"))
        let hasB555 = services.contains(Self.ble2ServiceUUID) || services.contains(CBUUID(string: "B555"))
        let hasHID = services.contains(Self.hidServiceUUID)
        let rssiVal = RSSI.intValue == 127 ? -95 : RSSI.intValue

        Task { @MainActor in
            let role = self.classifyRole(
                name: name,
                serviceUuids: services,
                mfgData: mfgData,
                ble1Mac: self.scanVehicleHintMac1,
                ble2Mac: self.scanVehicleHintMac2,
                vin: self.scanVehicleHintVin
            )
            let isZeeho = role > 0 || upper.hasPrefix("ZEEHO") || upper.hasPrefix("CFMOTO") || upper.contains("ZEEHO") || hasB354 || hasB555
            guard isZeeho else { return }

            self.peripherals[peripheral.identifier] = peripheral
            if !mfgData.isEmpty { self.discoveredMfgData[peripheral.identifier] = mfgData }
            if !services.isEmpty { self.discoveredAdvServices[peripheral.identifier] = services }

            let item = CandidateBikePeripheral(
                id: peripheral.identifier,
                name: name.isEmpty ? "ZEEHO-\(peripheral.identifier.uuidString.prefix(6))" : name,
                rssi: rssiVal,
                hasB354: hasB354 || role == 1,
                hasB555: hasB555 || role == 2,
                hasHID: hasHID,
                manufacturerDataHex: mfgData.prefix(12).hexString
            )
            if let idx = self.candidates.firstIndex(where: { $0.id == item.id }) {
                self.candidates[idx] = item
            } else {
                self.candidates.append(item)
            }
            self.candidates.sort { $0.rssi > $1.rssi }
            if self.isCalibratingDistance {
                self.recordCalibrationSample(role: role == 0 ? 1 : role, rssi: rssiVal)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.isConnected = true
            self.connectedName = peripheral.name ?? "ZEEHO"
            self.isBluetoothKeyConnected = true
            self.bluetoothKeyConnectedName = self.connectedName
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
            self.refreshBluetoothKeyConnectionStatus()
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
            self.refreshBluetoothKeyConnectionStatus()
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
            self.pendingCharDiscoveryCount = services.count
            for svc in services {
                peripheral.discoverCharacteristics(nil, for: svc)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            let chars = service.characteristics ?? []
            let svcUpper = service.uuid.uuidString.uppercased()
            if service.uuid == Self.ble1ServiceUUID || svcUpper.contains("B354") {
                for ch in chars {
                    let u = ch.uuid.uuidString.uppercased()
                    if ch.uuid == Self.ble1WriteUUID || u.contains("B356") { self.controlWriteChar = ch }
                    if ch.uuid == Self.ble1NotifyUUID || u.contains("B357") { self.controlNotifyChar = ch }
                }
            } else if service.uuid == Self.ble2ServiceUUID || svcUpper.contains("B555") {
                // 兼容原版 IosDeviceHostPort：B555 服务下的控制特征可能是 B356/B357 或 B557/B558
                for ch in chars {
                    let u = ch.uuid.uuidString.uppercased()
                    if (ch.uuid == Self.ble1WriteUUID || ch.uuid == Self.ble2WriteUUID || u.contains("B356") || u.contains("B557")) && self.controlWriteChar == nil {
                        self.controlWriteChar = ch
                    }
                    if (ch.uuid == Self.ble1NotifyUUID || ch.uuid == Self.ble2NotifyUUID || u.contains("B357") || u.contains("B558")) && self.controlNotifyChar == nil {
                        self.controlNotifyChar = ch
                    }
                }
            } else if service.uuid == Self.hidServiceUUID || svcUpper == "00001812-0000-1000-8000-00805F9B34FB" {
                for ch in chars where !self.hidCharacteristics.contains(where: { $0.uuid == ch.uuid }) {
                    self.hidCharacteristics.append(ch)
                }
            }

            self.pendingCharDiscoveryCount = max(0, self.pendingCharDiscoveryCount - 1)
            // 严格等待全部服务特征（包括 0x1812 HID）发现完成后，再开启控制通知并结束发现阶段！
            if self.pendingCharDiscoveryCount == 0 {
                let svcList = self.discoveredServices.map { String($0.uuid.uuidString.prefix(8)) }.joined(separator: ",")
                let writeShort = self.controlWriteChar.map { String($0.uuid.uuidString.prefix(8)) } ?? "无"
                DiagnosticsStore.log(
                    "BLE3",
                    "[\(peripheral.name ?? "BLE")] 发现服务=\(svcList) · 控制写=\(writeShort) · HID特征数=\(self.hidCharacteristics.count)",
                    level: .info
                )
                if let notifyChar = self.controlNotifyChar {
                    peripheral.setNotifyValue(true, for: notifyChar)
                } else if let cont = self.serviceReadyContinuation {
                    self.serviceReadyContinuation = nil
                    cont.resume(returning: true)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if let expected = self.pendingNotifyCharUUID, characteristic.uuid == expected, let cont = self.notifyContinuation {
                self.pendingNotifyCharUUID = nil
                self.notifyContinuation = nil
                if let error {
                    cont.resume(returning: (false, "att_\((error as NSError).code)"))
                } else {
                    cont.resume(returning: (characteristic.isNotifying, characteristic.isNotifying ? "ok" : "off"))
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
            if let expected = self.pendingReadCharUUID, characteristic.uuid == expected, let cont = self.readContinuation {
                self.pendingReadCharUUID = nil
                self.readContinuation = nil
                if let error {
                    cont.resume(returning: (nil, "att_\((error as NSError).code)"))
                } else {
                    cont.resume(returning: (characteristic.value ?? Data(), ""))
                }
                return
            }
            guard error == nil, let value = characteristic.value, !value.isEmpty else { return }
            let frames = self.parser.feed(value)
            for frame in frames {
                if frame.command == BikeFrameCodec.Cmd.periodicTelemetry || frame.command == BikeFrameCodec.Cmd.dashTelemetry {
                    let prevSummary = self.telemetry.lastFieldSummary
                    self.telemetry = BikeFrameCodec.parseTelemetry(frame: frame, existing: self.telemetry)
                    if frame.command == BikeFrameCodec.Cmd.dashTelemetry,
                       !self.telemetry.lastFieldSummary.isEmpty,
                       self.telemetry.lastFieldSummary != prevSummary,
                       prevSummary.isEmpty {
                        DiagnosticsStore.log("GAUGE", "首帧 0xF3 遥测字段：\(self.telemetry.lastFieldSummary)", level: .info)
                    }
                }
                if frame.command == BikeFrameCodec.Cmd.bleRssiResult && self.isCalibratingDistance {
                    let fields = BikeFrameCodec.decodeFields(frame.payload)
                    for field in fields where field.wireType == 0 {
                        let signed = Int(Int32(bitPattern: UInt32(truncatingIfNeeded: field.varint)))
                        let normalized = signed > 0 ? -signed : signed
                        if field.number == 1 {
                            self.recordCalibrationSample(role: 1, rssi: normalized)
                        } else if field.number == 2 {
                            self.recordCalibrationSample(role: 2, rssi: normalized)
                        }
                    }
                }
                if let expected = self.awaitedCommand,
                   (frame.command == expected || (expected == BikeFrameCodec.Cmd.defaultAck && frame.command == BikeFrameCodec.Cmd.dashTelemetry)),
                   let cont = self.frameContinuation {
                    self.awaitedCommand = nil
                    self.frameContinuation = nil
                    cont.resume(returning: frame)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let val: Int? = (error == nil && RSSI.intValue != 127) ? RSSI.intValue : nil
        Task { @MainActor in
            if let cont = self.rssiReadContinuation {
                self.rssiReadContinuation = nil
                cont.resume(returning: val)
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
