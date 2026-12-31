import CoreBluetooth
import Foundation

/// 蓝牙保护板（ANT 8-24S / JK / JBD 只读协议）完整实时遥测读数（1:1 对齐 Z-Link 电池详情字段）
struct ExternalBmsLiveReading: Equatable {
    var familyName: String          // "蚂蚁保护板" / "极空保护板" / "嘉佰达保护板"
    var voltageV: Double
    var currentA: Double
    var powerW: Int
    var socPercent: Int
    var socDouble: Double
    var sohPercent: Int?
    var chemistryName: String       // "三元锂" / "磷酸铁锂" / "钛酸锂"
    var capacityAh: Double
    var remainingAh: Double
    var cycleCount: Int?
    var chargeMosOn: Bool?
    var dischargeMosOn: Bool?
    var balanceOn: Bool?
    var mosTempC: Double?
    var balanceTempC: Double?
    var probeTempsC: [Double]       // T1..T4
    var cellVoltages: [Double]      // 单体电压 V（精度 0.001V）
    var protectionBits: UInt64
    var warningBits: UInt64
    var updatedAt: Date

    var cellCount: Int { cellVoltages.count }
    var minCellV: Double? { cellVoltages.min() }
    var maxCellV: Double? { cellVoltages.max() }
    var avgCellV: Double? {
        guard !cellVoltages.isEmpty else { return nil }
        return cellVoltages.reduce(0, +) / Double(cellVoltages.count)
    }
    var minCellIndex: Int? {
        guard let lo = minCellV else { return nil }
        return cellVoltages.firstIndex(of: lo)
    }
    var maxCellIndex: Int? {
        guard let hi = maxCellV else { return nil }
        return cellVoltages.firstIndex(of: hi)
    }
    var cellDeltaMv: Int? {
        guard let lo = minCellV, let hi = maxCellV else { return nil }
        return Int(((hi - lo) * 1000.0).rounded())
    }
    var maxTempC: Double? {
        let all = ([mosTempC, balanceTempC].compactMap { $0 }) + probeTempsC
        return all.max()
    }
    var isCharging: Bool { currentA < -0.25 || (powerW < -15) }
    var isDischarging: Bool { currentA > 0.35 || (powerW > 20) }

    var stateBadgeText: String {
        if isCharging { return "充电中" }
        if isDischarging { return "放电" }
        return "静止"
    }
}

/// 蚂蚁保护板（ANT BMS，如 ANT~BLE24EKCB-3A8L）与嘉佰达（JBD）只读流式解包器
struct MultiBmsStreamDecoder {
    static let antRealtimePollFrame = Data([0x7E, 0xA1, 0x01, 0x00, 0x00, 0xF5, 0x58, 0x62, 0xAA, 0x55])
    static let jbdBasicPollFrame = Data([0xDD, 0xA5, 0x03, 0x00, 0xFF, 0xFD, 0x77])
    static let jbdCellPollFrame = Data([0xDD, 0xA5, 0x04, 0x00, 0xFF, 0xFC, 0x77])

    private var buffer: [UInt8] = []
    private let maxBuffer = 4096
    private var lastJbdCells: [Double] = []

    mutating func clear() {
        buffer.removeAll()
        lastJbdCells.removeAll()
    }

    static func crc16Modbus<C: Collection>(_ bytes: C) -> UInt16 where C.Element == UInt8 {
        bytes.reduce(UInt16(0xFFFF)) { acc, byte in
            var crc = acc ^ UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1 == 0) ? (crc >> 1) : ((crc >> 1) ^ 0xA001)
            }
            return crc
        }
    }

    mutating func append(_ data: Data) -> [ExternalBmsLiveReading] {
        buffer.append(contentsOf: data.suffix(maxBuffer))
        if buffer.count > maxBuffer {
            buffer.removeFirst(buffer.count - maxBuffer)
        }
        var results: [ExternalBmsLiveReading] = []

        while buffer.count >= 6 {
            // 1) ANT BMS 新版 0x7E 0xA1/0xC1 0x11 帧（如 ANT~BLE24EKCB-3A8L）
            if buffer[0] == 0x7E && (buffer[1] == 0xA1 || buffer[1] == 0xC1) && buffer[2] == 0x11 && buffer[3] == 0x00 && buffer[4] == 0x00 {
                let len = Int(buffer[5])
                let frameLen = 8 + len
                if buffer.count < frameLen { break }
                let expectedCRC = Self.crc16Modbus(buffer[1..<(6 + len)])
                if buffer[frameLen - 2] == UInt8(truncatingIfNeeded: expectedCRC),
                   buffer[frameLen - 1] == UInt8(expectedCRC >> 8) {
                    if let reading = Self.decodeAntNewPayload(Array(buffer[6..<(6 + len)])) {
                        results.append(reading)
                    }
                    buffer.removeFirst(frameLen)
                    continue
                } else {
                    buffer.removeFirst()
                    continue
                }
            }

            // 2) ANT BMS 经典 140 字节 0xAA 0x55 0xAA 0xFF 帧
            if buffer.count >= 4 && buffer[0] == 0xAA && buffer[1] == 0x55 && buffer[2] == 0xAA && buffer[3] == 0xFF {
                if buffer.count < 140 { break }
                if let reading = Self.decodeAntLegacy140(Array(buffer[0..<140])) {
                    results.append(reading)
                    buffer.removeFirst(140)
                    continue
                }
            }

            // 3) JBD / 小象 BMS 0xDD <cmd> 0x00 <len> ... 0x77 帧
            if buffer[0] == 0xDD && (buffer[1] == 0x03 || buffer[1] == 0x04) && buffer[2] == 0x00 {
                let len = Int(buffer[3])
                let frameLen = 7 + len
                if buffer.count < frameLen { break }
                if buffer[frameLen - 1] == 0x77 {
                    let cmd = buffer[1]
                    let body = Array(buffer[4..<(4 + len)])
                    if cmd == 0x04 {
                        let count = body.count / 2
                        if (1...40).contains(count) {
                            lastJbdCells = (0..<count).compactMap { i in
                                let mv = (Int(body[i * 2]) << 8) | Int(body[i * 2 + 1])
                                let v = Double(mv) / 1000.0
                                return (0.5...5.5).contains(v) ? v : nil
                            }
                        }
                    } else if cmd == 0x03, let reading = Self.decodeJbdBasic(body, cachedCells: lastJbdCells) {
                        results.append(reading)
                    }
                    buffer.removeFirst(frameLen)
                    continue
                }
            }

            buffer.removeFirst()
        }
        return results
    }

    /// 解析 ANT 新版保护板实时帧（严格按 syssi/esphome-ant-bms & Z-Link 偏移提取 MOS/均衡/循环/电芯化学体系）
    private static func decodeAntNewPayload(_ bytes: [UInt8]) -> ExternalBmsLiveReading? {
        guard bytes.count >= 28 else { return nil }
        let tempCount = Int(bytes[2])
        let cellCount = Int(bytes[3])
        guard (1...48).contains(cellCount), tempCount <= 16 else { return nil }
        let core = 28 + 2 * cellCount + 2 * tempCount
        guard bytes.count >= core + 36 else { return nil }

        func u16(_ offset: Int) -> Int { Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) }
        func i16(_ offset: Int) -> Int { Int(Int16(bitPattern: UInt16(u16(offset)))) }
        func u32(_ offset: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | (UInt32(bytes[offset + $1]) << ($1 * 8)) }
        }
        func u64(_ offset: Int) -> UInt64 {
            (0..<8).reduce(UInt64(0)) { $0 | (UInt64(bytes[offset + $1]) << ($1 * 8)) }
        }
        func temp(_ offset: Int) -> Double? {
            guard offset + 1 < bytes.count else { return nil }
            let raw = i16(offset)
            guard raw != -40, (-45...160).contains(raw) else { return nil }
            return Double(raw)
        }

        let voltage = Double(u16(core + 4)) / 100.0
        let current = Double(i16(core + 6)) / 10.0
        let socInt = u16(core + 8)
        let sohRaw = u16(core + 10)
        guard voltage > 5.0, voltage <= 400.0, socInt <= 100 else { return nil }

        let cells: [Double] = (0..<cellCount).compactMap { idx in
            let raw = u16(28 + idx * 2)
            let val = Double(raw & 0x1FFF) / 1000.0
            return (raw != 0xFFFF && (0.5...5.5).contains(val)) ? val : nil
        }
        let temps: [Double] = (0..<tempCount).compactMap { idx in
            temp(28 + cellCount * 2 + idx * 2)
        }

        let mosTemp = temp(core)
        let balTemp = temp(core + 2)
        let disMosState = bytes[core + 12]
        let chgMosState = bytes[core + 13]
        let balState = bytes[core + 14]

        let totalAh = Double(u32(core + 16)) / 1_000_000.0
        let remainAh = Double(u32(core + 20)) / 1_000_000.0
        let cycleAh = Double(u32(core + 24)) / 1_000.0
        let powerW = Int(Int32(bitPattern: u32(core + 28)))

        let cycles: Int? = {
            guard totalAh >= 5.0, cycleAh >= 0 else { return nil }
            let c = Int((cycleAh / totalAh).rounded())
            return (0...20_000).contains(c) ? c : nil
        }()

        // 电芯化学体系识别：以单体真实电压物理特征为第一依据（防止不同固件 core+60 标志字将 20S 三元锂误判为磷酸铁锂导致额定电压跳成 64V）
        let chemistry: String = {
            let avg = cells.isEmpty ? (voltage / Double(max(1, cellCount))) : (cells.reduce(0, +) / Double(cells.count))
            let maxCell = cells.max() ?? avg
            if avg < 2.75 { return "钛酸锂" }
            // 三元锂物理判据：任意单体 ≥3.66V 或非极满电段均压 ≥3.42V（磷酸铁锂平台 3.20–3.36V，不可能稳定高于该值）
            if maxCell >= 3.66 || (avg >= 3.42 && socInt <= 95) {
                return "三元锂"
            }
            // 仅在中段 SOC（30%–90%）且均压落于 3.05V–3.38V 铁锂平台区时才判定为磷酸铁锂
            if (30...90).contains(socInt) && (3.05...3.38).contains(avg) {
                return "磷酸铁锂"
            }
            if core + 61 < bytes.count {
                let code = u16(core + 60)
                if code == 0xFAF3 || code == 0xFAF4 { return "钛酸锂" }
                if code == 0xFAF2 { return "三元锂" }
            }
            // AE3 Pro 20S 标准为三元锂
            return cellCount == 20 ? "三元锂" : "锂电池"
        }()

        let preciseSoc: Double = {
            if totalAh >= 5.0, remainAh >= 0, remainAh <= totalAh * 1.05 {
                let ratio = min(100.0, max(0.0, (remainAh / totalAh) * 100.0))
                if abs(ratio - Double(socInt)) <= 3.5 {
                    return (ratio * 10.0).rounded() / 10.0
                }
            }
            return Double(socInt)
        }()

        return ExternalBmsLiveReading(
            familyName: "蚂蚁保护板",
            voltageV: voltage,
            currentA: current,
            powerW: powerW,
            socPercent: socInt,
            socDouble: preciseSoc,
            sohPercent: (1...100).contains(sohRaw) ? sohRaw : 100,
            chemistryName: chemistry,
            capacityAh: totalAh,
            remainingAh: remainAh,
            cycleCount: cycles,
            chargeMosOn: chgMosState == 1,
            dischargeMosOn: disMosState == 1,
            balanceOn: balState == 1 || (core + 34 < bytes.count && u32(core + 32) != 0),
            mosTempC: mosTemp,
            balanceTempC: balTemp,
            probeTempsC: temps,
            cellVoltages: cells,
            protectionBits: u64(4),
            warningBits: u64(12),
            updatedAt: Date()
        )
    }

    private static func decodeAntLegacy140(_ b: [UInt8]) -> ExternalBmsLiveReading? {
        guard b.count == 140 else { return nil }
        func u16be(_ o: Int) -> Int { (Int(b[o]) << 8) | Int(b[o + 1]) }
        func i32be(_ o: Int) -> Int32 {
            Int32(bitPattern: (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3]))
        }
        let v = Double(u16be(4)) / 10.0
        guard (10.0...300.0).contains(v) else { return nil }
        var cells: [Double] = []
        for i in 0..<32 {
            let mv = u16be(6 + i * 2)
            if mv > 500 && mv < 5500 { cells.append(Double(mv) / 1000.0) }
        }
        let cur = Double(i32be(70)) / 10.0
        let soc = Int(b[74])
        guard (0...100).contains(soc), !cells.isEmpty else { return nil }
        let totalAh = Double(i32be(75)) / 1_000_000.0
        let remainAh = Double(i32be(79)) / 1_000_000.0
        let pwr = Int(i32be(111))
        var temps: [Double] = []
        for i in 0..<4 {
            let raw = Int(Int16(bitPattern: UInt16(u16be(93 + i * 2))))
            if (-40...150).contains(raw) && raw != 0 { temps.append(Double(raw)) }
        }
        return ExternalBmsLiveReading(
            familyName: "蚂蚁保护板",
            voltageV: v,
            currentA: cur,
            powerW: pwr,
            socPercent: soc,
            socDouble: Double(soc),
            sohPercent: 100,
            chemistryName: cells.count == 20 ? "三元锂" : "锂电池",
            capacityAh: totalAh,
            remainingAh: remainAh,
            cycleCount: nil,
            chargeMosOn: b[103] == 1,
            dischargeMosOn: b[104] == 1,
            balanceOn: b[105] != 0,
            mosTempC: Double(Int(Int16(bitPattern: UInt16(u16be(91))))),
            balanceTempC: nil,
            probeTempsC: temps,
            cellVoltages: cells,
            protectionBits: 0,
            warningBits: 0,
            updatedAt: Date()
        )
    }

    private static func decodeJbdBasic(_ b: [UInt8], cachedCells: [Double]) -> ExternalBmsLiveReading? {
        guard b.count >= 23 else { return nil }
        func u16be(_ o: Int) -> Int { (Int(b[o]) << 8) | Int(b[o + 1]) }
        let v = Double(u16be(0)) / 100.0
        let cur = Double(Int16(bitPattern: UInt16(u16be(2)))) / 100.0
        let remAh = Double(u16be(4)) / 100.0
        let totAh = Double(u16be(6)) / 100.0
        let cycles = u16be(8)
        let soc = Int(b[19])
        let fet = b[20]
        let cellsCount = Int(b[21])
        let tempCount = Int(b[22])
        guard (5.0...300.0).contains(v), (0...100).contains(soc) else { return nil }
        var temps: [Double] = []
        for i in 0..<tempCount where 23 + i * 2 + 1 < b.count {
            let k10 = u16be(23 + i * 2)
            let c = (Double(k10) - 2731.0) / 10.0
            if (-45.0...150.0).contains(c) { temps.append((c * 10.0).rounded() / 10.0) }
        }
        return ExternalBmsLiveReading(
            familyName: "嘉佰达保护板",
            voltageV: v,
            currentA: -cur,
            powerW: Int((v * (-cur)).rounded()),
            socPercent: soc,
            socDouble: totAh > 1 ? min(100.0, max(0.0, (remAh / totAh * 1000.0).rounded() / 10.0)) : Double(soc),
            sohPercent: 100,
            chemistryName: cellsCount == 20 ? "三元锂" : "锂电池",
            capacityAh: totAh,
            remainingAh: remAh,
            cycleCount: cycles,
            chargeMosOn: (fet & 0x01) != 0,
            dischargeMosOn: (fet & 0x02) != 0,
            balanceOn: u16be(12) != 0,
            mosTempC: temps.first,
            balanceTempC: nil,
            probeTempsC: temps,
            cellVoltages: cachedCells,
            protectionBits: UInt64(u16be(16)),
            warningBits: 0,
            updatedAt: Date()
        )
    }
}

/// 独立 CoreBluetooth 外部电池 BMS 管理器（与车机双蓝牙完全隔离，支持按车关联、静默自动重连与自动覆盖持久化电池设置）
@MainActor
final class ExternalBmsManager: NSObject, ObservableObject {
    static let shared = ExternalBmsManager()

    struct DiscoveredBmsDevice: Identifiable, Equatable, Codable {
        let id: UUID
        var name: String
        var familyLabel: String
        var rssi: Int
        var boundVin: String?
    }

    @Published private(set) var isScanning = false
    @Published private(set) var isConnected = false
    @Published private(set) var isConnecting = false
    @Published private(set) var statusText = "未连接保护板（仅只读监控，绝不写参数）"
    @Published private(set) var discoveredDevices: [DiscoveredBmsDevice] = []
    @Published private(set) var rememberedDevice: DiscoveredBmsDevice?
    @Published private(set) var connectedDeviceName: String?
    @Published private(set) var reading: ExternalBmsLiveReading?
    @Published private(set) var rxFrameCount = 0
    private(set) var txFrameCount = 0

    /// 收到有效 BMS 规格（串数 + 总容量）时的自动持久化回调
    var onValidProfileReceived: ((ExternalBmsLiveReading) -> Void)?

    nonisolated private static let ffe0 = CBUUID(string: "FFE0")
    nonisolated private static let ffe1 = CBUUID(string: "FFE1")
    nonisolated private static let fff0 = CBUUID(string: "FFF0")
    nonisolated private static let ff00 = CBUUID(string: "FF00")
    nonisolated private static let ff01 = CBUUID(string: "FF01")
    nonisolated private static let ff02 = CBUUID(string: "FF02")

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var candidateChannels: [(notify: CBCharacteristic, write: CBCharacteristic)] = []
    private var activeChannelIndex = 0
    private var writeWithoutResponse = true
    private var decoder = MultiBmsStreamDecoder()
    private var pollTask: Task<Void, Never>?
    private var manuallyDisconnected = false
    private var pendingAutoConnectUUID: UUID?

    private let savedDeviceKey = "zeehocoui.native.bms.remembered.v1"
    private let legacyRememberedKey = "zeehocoui.external.remembered.v1"

    private override init() {
        super.init()
        loadRemembered()
    }

    private func loadRemembered() {
        if let data = UserDefaults.standard.data(forKey: savedDeviceKey),
           let decoded = try? JSONDecoder().decode(DiscoveredBmsDevice.self, from: data) {
            rememberedDevice = decoded
            return
        }
        // 无缝读取旧版 KMP zeehocoui.external.remembered.v1 已记住的 ANT~BLE24EKCB-3A8L！
        if let raw = UserDefaults.standard.string(forKey: legacyRememberedKey),
           let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let idStr = JSONValue.string(obj["id"]),
           let uuid = UUID(uuidString: idStr) {
            let name = JSONValue.string(obj["name"]) ?? "ANT~BLE"
            let fam = (JSONValue.string(obj["family"]) ?? "").uppercased().contains("JBD") ? "嘉佰达保护板" : "蚂蚁保护板"
            let migrated = DiscoveredBmsDevice(id: uuid, name: name, familyLabel: fam, rssi: -60, boundVin: nil)
            rememberedDevice = migrated
            saveRemembered(migrated)
            DiagnosticsStore.log("BMS", "已无感迁移旧版已绑定保护板：\(name)", level: .ok)
        }
    }

    private func saveRemembered(_ dev: DiscoveredBmsDevice?) {
        rememberedDevice = dev
        if let dev, let data = try? JSONEncoder().encode(dev) {
            UserDefaults.standard.set(data, forKey: savedDeviceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: savedDeviceKey)
        }
    }

    private func ensureCentral() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    /// 打开 App 或回到前台时静默重连已启用的保护板
    func autoConnectIfRemembered(currentVin: String?) {
        guard !manuallyDisconnected, !isConnected, !isConnecting, let remembered = rememberedDevice else { return }
        if let bound = remembered.boundVin, !bound.isEmpty, let vin = currentVin, !vin.isEmpty, bound != vin {
            return
        }
        ensureCentral()
        guard let central else { return }
        if central.state != .poweredOn {
            pendingAutoConnectUUID = remembered.id
            return
        }
        let retrieved = central.retrievePeripherals(withIdentifiers: [remembered.id])
        if let p = retrieved.first {
            peripherals[p.identifier] = p
            connectPeripheral(p, displayItem: remembered)
        }
    }

    func bindRememberedToVin(_ vin: String?) {
        guard var rem = rememberedDevice else { return }
        rem.boundVin = vin
        saveRemembered(rem)
    }

    func forgetRemembered() {
        disconnect(manual: true)
        saveRemembered(nil)
        reading = nil
    }

    func startScan() {
        ensureCentral()
        discoveredDevices.removeAll()
        guard let central else { return }
        guard central.state == .poweredOn else {
            statusText = "请先开启系统蓝牙并授予蓝牙权限"
            return
        }
        isScanning = true
        statusText = "正在扫描附近的蚂蚁/极空/嘉佰达保护板…"

        // 先拾取已被 iOS 系统连接托管的外设
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.ffe0, Self.fff0, Self.ff00])
        for p in connected {
            let name = (p.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Self.isExcludedName(name) else { continue }
            peripherals[p.identifier] = p
            let item = DiscoveredBmsDevice(
                id: p.identifier,
                name: name.isEmpty ? "BMS-\(p.identifier.uuidString.prefix(6))" : name,
                familyLabel: Self.classifyFamily(name: name, services: [Self.ffe0]),
                rssi: -55,
                boundVin: rememberedDevice?.id == p.identifier ? rememberedDevice?.boundVin : nil
            )
            discoveredDevices.append(item)
        }

        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        DiagnosticsStore.log("BMS", "开始扫描蓝牙 BMS 外设")

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, self.isScanning else { return }
            self.stopScan()
        }
    }

    func stopScan() {
        central?.stopScan()
        isScanning = false
        if !isConnected && !isConnecting {
            statusText = discoveredDevices.isEmpty ? "扫描结束，未发现可用保护板" : "已发现 \(discoveredDevices.count) 台保护板"
        }
    }

    func connect(device: DiscoveredBmsDevice, bindVin: String?) {
        manuallyDisconnected = false
        stopScan()
        disconnect(manual: false)
        ensureCentral()
        guard let central else { return }
        var target = peripherals[device.id]
        if target == nil {
            target = central.retrievePeripherals(withIdentifiers: [device.id]).first
        }
        guard let p = target else {
            statusText = "外设句柄已过期，请重新扫描"
            return
        }
        peripherals[p.identifier] = p
        var saved = device
        if let bindVin, !bindVin.isEmpty { saved.boundVin = bindVin }
        saveRemembered(saved)
        connectPeripheral(p, displayItem: saved)
    }

    private func connectPeripheral(_ p: CBPeripheral, displayItem: DiscoveredBmsDevice) {
        guard let central else { return }
        activePeripheral = p
        p.delegate = self
        isConnecting = true
        connectedDeviceName = displayItem.name
        rxFrameCount = 0
        txFrameCount = 0
        candidateChannels.removeAll()
        activeChannelIndex = 0
        decoder.clear()
        statusText = "正在连接 \(displayItem.name)…"
        DiagnosticsStore.log("BMS", "正在连接保护板：\(displayItem.name)")
        central.connect(p, options: nil)
    }

    func disconnect(manual: Bool = true) {
        if manual { manuallyDisconnected = true }
        pollTask?.cancel()
        pollTask = nil
        if let p = activePeripheral {
            central?.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        candidateChannels.removeAll()
        isConnected = false
        isConnecting = false
        connectedDeviceName = nil
        decoder.clear()
        if manual {
            statusText = "已手动断开保护板"
        }
    }

    private func startPollingLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var noReplyTicks = 0
            var tickIndex = 0
            while !Task.isCancelled {
                guard let self, self.isConnected, let p = self.activePeripheral,
                      self.activeChannelIndex < self.candidateChannels.count else { break }
                let pair = self.candidateChannels[self.activeChannelIndex]
                let writeChar = pair.write

                let writeType: CBCharacteristicWriteType = {
                    if self.writeWithoutResponse && writeChar.properties.contains(.writeWithoutResponse) {
                        return .withoutResponse
                    }
                    if writeChar.properties.contains(.write) {
                        return .withResponse
                    }
                    return .withoutResponse
                }()

                let isJbd = (self.rememberedDevice?.familyLabel ?? "").contains("嘉佰达") || writeChar.uuid == Self.ff02
                let frame: Data
                if isJbd {
                    frame = (tickIndex % 2 == 0) ? MultiBmsStreamDecoder.jbdBasicPollFrame : MultiBmsStreamDecoder.jbdCellPollFrame
                } else {
                    frame = MultiBmsStreamDecoder.antRealtimePollFrame
                }
                p.writeValue(frame, for: writeChar, type: writeType)
                self.txFrameCount += 1
                tickIndex += 1

                try? await Task.sleep(nanoseconds: 2_200_000_000)
                guard !Task.isCancelled else { break }
                if self.rxFrameCount == 0 {
                    noReplyTicks += 1
                    if noReplyTicks == 2 {
                        // 3.6 秒未收到任何回包：先翻转写模式，若有备选通道则自动切换通道
                        self.writeWithoutResponse.toggle()
                        if self.candidateChannels.count > 1 {
                            self.activeChannelIndex = (self.activeChannelIndex + 1) % self.candidateChannels.count
                            let nextNotify = self.candidateChannels[self.activeChannelIndex].notify
                            p.setNotifyValue(true, for: nextNotify)
                        }
                    }
                } else {
                    noReplyTicks = 0
                }
            }
        }
    }

    nonisolated private static func isExcludedName(_ name: String) -> Bool {
        let u = name.uppercased()
        if u.isEmpty { return true }
        return u.hasPrefix("ZEEHO") || u.hasPrefix("CFMOTO") || u.contains("AIRPODS") || u.contains("WATCH") || u.contains("FARDRIVER")
    }

    nonisolated private static func classifyFamily(name: String, services: [CBUUID]) -> String {
        let u = name.uppercased()
        if u.contains("ANT") || u.contains("蚂蚁") { return "蚂蚁保护板" }
        if u.contains("JK") || u.contains("JIKONG") || u.contains("极空") { return "极空保护板" }
        if u.contains("JBD") || u.contains("XIAOXIANG") || services.contains(ff00) { return "嘉佰达保护板" }
        return "蚂蚁保护板"
    }
}

extension ExternalBmsManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn {
                if let uuid = self.pendingAutoConnectUUID {
                    self.pendingAutoConnectUUID = nil
                    if let rem = self.rememberedDevice, rem.id == uuid {
                        self.autoConnectIfRemembered(currentVin: rem.boundVin)
                    }
                }
            } else {
                self.isScanning = false
                self.isConnected = false
                self.isConnecting = false
                self.statusText = "系统蓝牙未开启"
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
        guard !Self.isExcludedName(name) else { return }
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let upper = name.uppercased()
        let isLikelyBms = upper.contains("ANT") || upper.contains("BMS") || upper.contains("BLE")
            || upper.contains("JBD") || upper.contains("JK") || services.contains(Self.ffe0) || services.contains(Self.ff00)
        guard isLikelyBms else { return }

        let rssiVal = RSSI.intValue == 127 ? -95 : RSSI.intValue
        let fam = Self.classifyFamily(name: name, services: services)

        Task { @MainActor in
            self.peripherals[peripheral.identifier] = peripheral
            let item = DiscoveredBmsDevice(
                id: peripheral.identifier,
                name: name,
                familyLabel: fam,
                rssi: rssiVal,
                boundVin: self.rememberedDevice?.id == peripheral.identifier ? self.rememberedDevice?.boundVin : nil
            )
            if let idx = self.discoveredDevices.firstIndex(where: { $0.id == item.id }) {
                self.discoveredDevices[idx] = item
            } else {
                self.discoveredDevices.append(item)
            }
            self.discoveredDevices.sort { $0.rssi > $1.rssi }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.isConnecting = false
            self.isConnected = true
            self.statusText = "已连接，正在发现保护板数据通道…"
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.isConnecting = false
            self.isConnected = false
            self.statusText = "连接保护板失败：\(error?.localizedDescription ?? "未知错误")"
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.pollTask?.cancel()
            self.pollTask = nil
            self.isConnected = false
            self.isConnecting = false
            self.candidateChannels.removeAll()
            self.statusText = self.manuallyDisconnected ? "已断开保护板" : "保护板连接已断开"
        }
    }
}

extension ExternalBmsManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard error == nil, let services = peripheral.services, !services.isEmpty else {
                self.statusText = "未发现保护板蓝牙服务"
                return
            }
            for svc in services {
                peripheral.discoverCharacteristics(nil, for: svc)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            guard error == nil else { return }
            let chars = service.characteristics ?? []

            // 1. 优先匹配 ANT 标准 FFE1 单特征读写通知通道
            if let ffe1Char = chars.first(where: { $0.uuid == Self.ffe1 }) {
                self.candidateChannels.insert((notify: ffe1Char, write: ffe1Char), at: 0)
            }
            // 2. 匹配 JBD 标准 FF01(notify) + FF02(write)
            if let ff01 = chars.first(where: { $0.uuid == Self.ff01 }),
               let ff02 = chars.first(where: { $0.uuid == Self.ff02 }) {
                self.candidateChannels.append((notify: ff01, write: ff02))
            }
            // 3. 通用备选 notify + write 组合
            let notifyChars = chars.filter { $0.properties.contains(.notify) || $0.properties.contains(.indicate) }
            let writeChars = chars.filter { $0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write) }
            for n in notifyChars {
                for w in writeChars {
                    if !self.candidateChannels.contains(where: { $0.notify.uuid == n.uuid && $0.write.uuid == w.uuid }) {
                        self.candidateChannels.append((notify: n, write: w))
                    }
                }
            }

            if self.pollTask == nil, let primary = self.candidateChannels.first {
                self.activeChannelIndex = 0
                self.writeWithoutResponse = primary.write.properties.contains(.writeWithoutResponse)
                peripheral.setNotifyValue(true, for: primary.notify)
                self.statusText = "通道就绪，正在读取实时单体与容量…"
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
                self.rxFrameCount += parsed.count
                self.statusText = String(
                    format: "%@ · %dS · %.2fV · 压差 %dmV",
                    latest.familyName,
                    latest.cellCount,
                    latest.voltageV,
                    latest.cellDeltaMv ?? 0
                )
                if latest.cellCount >= 4 && latest.capacityAh >= 5.0 {
                    self.onValidProfileReceived?(latest)
                }
            }
        }
    }
}
