import CoreBluetooth
import Foundation

/// 蚂蚁保护板（ANT BMS，如 ANT~BLE24EKCB-3A8L）只读实时遥测数据
/// 帧协议参考 MIT 开源项目 maibms（仅发送只读查询指令，绝不下发任何写参数/开关 MOS 指令）
struct AntBMSReading: Equatable {
    let voltageV: Double
    let currentA: Double
    let powerW: Int
    let socPercent: Int
    let sohPercent: Int?
    let stateCode: Int
    let capacityAh: Double
    let remainingAh: Double
    let cellVoltages: [Double?]
    let temperaturesC: [Double?]
    let mosTempC: Double?
    let protectionBits: UInt64
    let warningBits: UInt64
    let updatedAt: Date

    var cellCount: Int { cellVoltages.count }

    var minCellV: Double? { cellVoltages.compactMap { $0 }.min() }
    var maxCellV: Double? { cellVoltages.compactMap { $0 }.max() }

    /// 单体最大压差（毫伏 mV）
    var cellDeltaMv: Int? {
        guard let lo = minCellV, let hi = maxCellV else { return nil }
        return Int(((hi - lo) * 1000.0).rounded())
    }

    var maxTempC: Double? { temperaturesC.compactMap { $0 }.max() }

    var alarmBits: UInt64 {
        let stateBits = Array(17...30) + [35, 36, 37, 39, 40, 41, 42, 45, 48, 50, 51, 52]
        let mask = stateBits.reduce(UInt64(0)) { $0 | (UInt64(1) << $1) }
        return warningBits & ~mask
    }

    var hasAlarm: Bool { protectionBits != 0 || alarmBits != 0 }

    static func decodePayload(_ data: Data) -> AntBMSReading? {
        let bytes = [UInt8](data)
        guard bytes.count >= 28 else { return nil }
        let tempCount = Int(bytes[2])
        let cellCount = Int(bytes[3])
        guard (1...64).contains(cellCount), tempCount <= 16 else { return nil }
        let core = 28 + 2 * cellCount + 2 * tempCount
        guard bytes.count >= core + 70 else { return nil }

        func u16(_ offset: Int) -> Int { Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) }
        func i16(_ offset: Int) -> Int { Int(Int16(bitPattern: UInt16(u16(offset)))) }
        func u32(_ offset: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | (UInt32(bytes[offset + $1]) << ($1 * 8)) }
        }
        func u64(_ offset: Int) -> UInt64 {
            (0..<8).reduce(UInt64(0)) { $0 | (UInt64(bytes[offset + $1]) << ($1 * 8)) }
        }
        func temp(_ offset: Int) -> Double? {
            let raw = i16(offset)
            guard raw != -40, (-50...200).contains(raw) else { return nil }
            return Double(raw)
        }

        let voltage = Double(u16(core + 4)) / 100.0
        let soc = u16(core + 8)
        let soh = u16(core + 10)
        guard voltage > 0, voltage <= 650, soc <= 100 else { return nil }

        let cells: [Double?] = (0..<cellCount).map { idx in
            let raw = u16(28 + idx * 2)
            let val = Double(raw & 0x1FFF) / 1000.0
            return (raw != 0xFFFF && (0.5...6.0).contains(val)) ? val : nil
        }
        let temps: [Double?] = (0..<tempCount).map { idx in
            temp(28 + cellCount * 2 + idx * 2)
        }

        return AntBMSReading(
            voltageV: voltage,
            currentA: Double(i16(core + 6)) / 10.0,
            powerW: Int(Int32(bitPattern: u32(core + 28))),
            socPercent: soc,
            sohPercent: soh <= 100 ? soh : nil,
            stateCode: Int(bytes[1]),
            capacityAh: Double(u32(core + 16)) / 1_000_000.0,
            remainingAh: Double(u32(core + 20)) / 1_000_000.0,
            cellVoltages: cells,
            temperaturesC: temps,
            mosTempC: temp(core),
            protectionBits: u64(4),
            warningBits: u64(12),
            updatedAt: Date()
        )
    }
}

/// ANT BMS 流式解包器（校验 Modbus CRC-16）
struct AntBMSStreamDecoder {
    /// 只读实时遥测请求报文（无任何控制/写入权限）
    static let realtimePollFrame = Data([0x7E, 0xA1, 0x01, 0x00, 0x00, 0xF5, 0x58, 0x62, 0xAA, 0x55])

    private var buffer: [UInt8] = []
    private let maxBuffer = 4096

    mutating func clear() {
        buffer.removeAll()
    }

    static func crc16<C: Collection>(_ bytes: C) -> UInt16 where C.Element == UInt8 {
        bytes.reduce(UInt16(0xFFFF)) { acc, byte in
            var crc = acc ^ UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1 == 0) ? (crc >> 1) : ((crc >> 1) ^ 0xA001)
            }
            return crc
        }
    }

    mutating func append(_ data: Data) -> [AntBMSReading] {
        buffer.append(contentsOf: data.suffix(maxBuffer))
        if buffer.count > maxBuffer {
            buffer.removeFirst(buffer.count - maxBuffer)
        }
        var results: [AntBMSReading] = []
        while buffer.count >= 6 {
            guard buffer[0] == 0x7E,
                  buffer[1] == 0xA1 || buffer[1] == 0xC1,
                  buffer[2] == 0x11,
                  buffer[3] == 0x00,
                  buffer[4] == 0x00 else {
                buffer.removeFirst()
                continue
            }
            let len = Int(buffer[5])
            let frameLen = 8 + len
            guard buffer.count >= frameLen else { break }
            let expectedCRC = Self.crc16(buffer[1..<(6 + len)])
            if buffer[frameLen - 2] == UInt8(truncatingIfNeeded: expectedCRC),
               buffer[frameLen - 1] == UInt8(expectedCRC >> 8) {
                if let reading = AntBMSReading.decodePayload(Data(buffer[6..<(6 + len)])) {
                    results.append(reading)
                }
                buffer.removeFirst(frameLen)
            } else {
                buffer.removeFirst()
            }
        }
        return results
    }
}

/// ANT BMS 蓝牙只读客户端（支持 FFE0/FFE1 与 FFF0 备选通道）
@MainActor
final class AntBMSManager: NSObject, ObservableObject {
    static let shared = AntBMSManager()

    struct DiscoveredBMS: Identifiable, Equatable {
        let id: UUID
        let name: String
        var rssi: Int
    }

    @Published private(set) var isScanning = false
    @Published private(set) var isConnected = false
    @Published private(set) var statusText = "未连接保护板（仅只读监控）"
    @Published private(set) var devices: [DiscoveredBMS] = []
    @Published private(set) var connectedName: String?
    @Published private(set) var reading: AntBMSReading?
    @Published private(set) var frameCount = 0

    nonisolated private static let ffe0 = CBUUID(string: "FFE0")
    nonisolated private static let ffe1 = CBUUID(string: "FFE1")
    nonisolated private static let fff0 = CBUUID(string: "FFF0")

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var decoder = AntBMSStreamDecoder()
    private var pollTask: Task<Void, Never>?

    private let savedIDKey = "zeeholite.antbms.savedId.v1"
    private let savedNameKey = "zeeholite.antbms.savedName.v1"

    private override init() {
        super.init()
    }

    private func ensureCentral() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    func startScan() {
        ensureCentral()
        devices.removeAll()
        peripherals.removeAll()
        guard let central else { return }
        guard central.state == .poweredOn else {
            statusText = "请先开启系统蓝牙"
            return
        }
        isScanning = true
        statusText = "正在扫描 ANT 保护板（如 ANT~BLE24…）…"
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        DiagnosticsStore.log("BMS", "开始扫描 ANT BMS 保护板")

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, self.isScanning else { return }
            self.stopScan()
        }
    }

    func stopScan() {
        central?.stopScan()
        isScanning = false
        if !isConnected {
            statusText = devices.isEmpty ? "未发现 ANT 保护板，请唤醒电池后重试" : "已发现 \(devices.count) 台保护板"
        }
    }

    func connect(device: DiscoveredBMS) {
        stopScan()
        disconnect()
        guard let p = peripherals[device.id], let central else { return }
        activePeripheral = p
        p.delegate = self
        connectedName = device.name
        statusText = "正在连接 \(device.name)…"
        UserDefaults.standard.set(device.id.uuidString, forKey: savedIDKey)
        UserDefaults.standard.set(device.name, forKey: savedNameKey)
        DiagnosticsStore.log("BMS", "连接 ANT BMS：\(device.name)")
        central.connect(p, options: nil)
    }

    func disconnect() {
        pollTask?.cancel()
        pollTask = nil
        if let p = activePeripheral {
            central?.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        writeChar = nil
        notifyChar = nil
        isConnected = false
        connectedName = nil
        decoder.clear()
        statusText = "已断开保护板"
    }

    private func startPollingLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isConnected, let p = self.activePeripheral, let w = self.writeChar else { break }
                let type: CBCharacteristicWriteType = w.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
                p.writeValue(AntBMSStreamDecoder.realtimePollFrame, for: w, type: type)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }
}

extension AntBMSManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state != .poweredOn {
                self.isScanning = false
                self.isConnected = false
                self.statusText = "蓝牙未就绪"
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
        let matches = upper.contains("ANT") || upper.contains("BMS") || services.contains(Self.ffe0)
        guard matches, !upper.hasPrefix("ZEEHO"), !upper.hasPrefix("CFMOTO") else { return }

        let rssiVal = RSSI.intValue == 127 ? -99 : RSSI.intValue
        Task { @MainActor in
            self.peripherals[peripheral.identifier] = peripheral
            let item = DiscoveredBMS(
                id: peripheral.identifier,
                name: name.isEmpty ? "BMS-\(peripheral.identifier.uuidString.prefix(6))" : name,
                rssi: rssiVal
            )
            if let idx = self.devices.firstIndex(where: { $0.id == item.id }) {
                self.devices[idx] = item
            } else {
                self.devices.append(item)
                DiagnosticsStore.log("BMS", "发现保护板：\(item.name) RSSI=\(item.rssi)")
            }
            self.devices.sort { $0.rssi > $1.rssi }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.isConnected = true
            self.statusText = "已连接，正在发现 FFE0 服务…"
            peripheral.discoverServices([Self.ffe0, Self.fff0])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.isConnected = false
            self.statusText = "保护板连接失败：\(error?.localizedDescription ?? "未知错误")"
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.pollTask?.cancel()
            self.pollTask = nil
            self.isConnected = false
            self.writeChar = nil
            self.notifyChar = nil
            self.statusText = "保护板已断开"
        }
    }
}

extension AntBMSManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard error == nil, let services = peripheral.services, !services.isEmpty else {
                self.statusText = "未发现 FFE0/FFF0 服务"
                return
            }
            for service in services {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            guard error == nil else { return }
            let chars = service.characteristics ?? []
            if let ffe1Char = chars.first(where: { $0.uuid == Self.ffe1 }) {
                self.writeChar = ffe1Char
                self.notifyChar = ffe1Char
                peripheral.setNotifyValue(true, for: ffe1Char)
                self.statusText = "已订阅 FFE1，正在拉取实时电池数据…"
                DiagnosticsStore.log("BMS", "ANT BMS FFE1 通道就绪", level: .ok)
                self.startPollingLoop()
                return
            }
            // 备选双特征通道（notify + write）
            let nChar = chars.first { $0.properties.contains(.notify) || $0.properties.contains(.indicate) }
            let wChar = chars.first { $0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write) }
            if let nChar, let wChar, self.notifyChar == nil {
                self.notifyChar = nChar
                self.writeChar = wChar
                peripheral.setNotifyValue(true, for: nChar)
                self.statusText = "已订阅备选通道，正在读取电池数据…"
                self.startPollingLoop()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value, !value.isEmpty else { return }
        Task { @MainActor in
            let parsed = self.decoder.append(value)
            if let latest = parsed.last {
                self.reading = latest
                self.frameCount += parsed.count
                self.statusText = String(format: "在线 · %.2fV · %d串 · 压差 %dmV", latest.voltageV, latest.cellCount, latest.cellDeltaMv ?? 0)
            }
        }
    }
}
