import CoreLocation
import Foundation

/// 轨迹坐标点
struct RideCoordinate: Codable, Equatable, Hashable {
    let latitude: Double
    let longitude: Double
    let speedKph: Double
    let timestamp: TimeInterval

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// 单次骑行行程
struct RideTrack: Identifiable, Equatable {
    let id: String
    let dayKey: String
    let startTimeText: String
    let endTimeText: String?
    let mileageKm: Double
    let durationMinutes: Int
    let maxSpeedKph: Double?
    let avgSpeedKph: Double?
    let startAddress: String?
    let endAddress: String?
    let accelTimes: Int
    let brakeTimes: Int
    let bendTimes: Int
    let socUsed: Double?
    let points: [RideCoordinate]

    var hasRoute: Bool { points.count >= 2 }

    var durationText: String {
        guard durationMinutes > 0 else { return "--" }
        if durationMinutes < 60 { return "\(durationMinutes) 分钟" }
        let h = durationMinutes / 60
        let m = durationMinutes % 60
        return m > 0 ? "\(h) 小时 \(m) 分" : "\(h) 小时"
    }
}

/// 月度 / 单日骑行汇总
struct RideSummaryStats: Equatable {
    var todayMileageKm: Double = 0
    var todayMinutes: Int = 0
    var todayMaxSpeedKph: Double = 0
    var lastMileageKm: Double = 0
    var lastMinutes: Int = 0
    var monthMileageKm: Double = 0
    var monthMinutes: Int = 0
    var monthRideDays: Int = 0
    var monthMaxSpeedKph: Double = 0
    var accelTimes: Int = 0
    var brakeTimes: Int = 0
    var bendTimes: Int = 0
}

/// 本地充放电台账记录（自动/手动采集，用于计算实际百公里能耗与充满估算）
struct ChargeLedgerEntry: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case charge = "充电"
        case ride = "放电"
        case snapshot = "采样"
    }

    let id: UUID
    let timestamp: Date
    let vin: String
    let kind: Kind
    let soc: Int
    let voltage: Double?
    let powerW: Double?
    let totalMileageKm: Double
    let note: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        vin: String,
        kind: Kind,
        soc: Int,
        voltage: Double? = nil,
        powerW: Double? = nil,
        totalMileageKm: Double,
        note: String = ""
    ) {
        self.id = id
        self.timestamp = timestamp
        self.vin = vin
        self.kind = kind
        self.soc = soc
        self.voltage = voltage
        self.powerW = powerW
        self.totalMileageKm = totalMileageKm
        self.note = note
    }
}

/// 电池标称配置（用于估算充满剩余时间与实际续航）
struct BatterySpecConfig: Codable, Equatable {
    var nominalVoltageV: Double = 72.0
    var capacityAh: Double = 32.0
    var chargerPowerW: Double = 600.0

    var totalWh: Double { nominalVoltageV * capacityAh }

    func estimateFullMinutes(currentSoc: Int, livePowerW: Double?) -> Int? {
        guard currentSoc < 100 else { return 0 }
        let remainWh = totalWh * Double(100 - currentSoc) / 100.0
        let watts = max(120.0, abs(livePowerW ?? 0) > 50 ? abs(livePowerW!) : chargerPowerW)
        // 末端涓流按 1.12 系数温和修正
        return max(1, Int(((remainWh / watts) * 60.0 * 1.12).rounded()))
    }
}

/// 本地充放电台账持久化管理
@MainActor
final class ChargeLedgerStore: ObservableObject {
    static let shared = ChargeLedgerStore()

    @Published private(set) var entries: [ChargeLedgerEntry] = []
    @Published var batterySpec: BatterySpecConfig = BatterySpecConfig()

    private let entriesKey = "zeeholite.ledger.entries.v1"
    private let specKey = "zeeholite.battery.spec.v1"

    private init() {
        load()
    }

    func load() {
        if let data = UserDefaults.standard.data(forKey: entriesKey),
           let decoded = try? JSONDecoder().decode([ChargeLedgerEntry].self, from: data) {
            entries = decoded
        }
        if let data = UserDefaults.standard.data(forKey: specKey),
           let decoded = try? JSONDecoder().decode(BatterySpecConfig.self, from: data) {
            batterySpec = decoded
        }
    }

    func saveSpec(_ spec: BatterySpecConfig) {
        batterySpec = spec
        if let data = try? JSONEncoder().encode(spec) {
            UserDefaults.standard.set(data, forKey: specKey)
        }
    }

    /// 每次车辆刷新时去重追加一条有效采样（距离上次 ≥ 10 分钟或电量/充电态变化时落盘）
    func recordAutomaticSnapshot(vehicle: Vehicle) {
        let now = Date()
        if let last = entries.first(where: { $0.vin == vehicle.vinNo }) {
            let dt = now.timeIntervalSince(last.timestamp)
            let sameSoc = last.soc == vehicle.soc
            let sameKind = (vehicle.isCharging && last.kind == .charge) || (!vehicle.isCharging && last.kind != .charge)
            if dt < 600 && sameSoc && sameKind {
                return
            }
        }
        let kind: ChargeLedgerEntry.Kind = vehicle.isCharging ? .charge : .ride
        let entry = ChargeLedgerEntry(
            timestamp: now,
            vin: vehicle.vinNo,
            kind: kind,
            soc: vehicle.soc,
            voltage: vehicle.voltage,
            powerW: vehicle.powerW,
            totalMileageKm: vehicle.totalMileageKm,
            note: vehicle.isCharging ? "自动采集（充电中）" : "自动采集"
        )
        add(entry)
    }

    func add(_ entry: ChargeLedgerEntry) {
        entries.insert(entry, at: 0)
        if entries.count > 200 {
            entries = Array(entries.prefix(200))
        }
        persistEntries()
    }

    func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        persistEntries()
    }

    func clearAll() {
        entries.removeAll()
        persistEntries()
    }

    /// 根据同车放电区间估算实际满电续航（km）与每公里耗电（Wh/km）
    func consumptionStats(for vin: String) -> (whPerKm: Double?, estimatedFullRangeKm: Double?) {
        let list = entries.filter { $0.vin == vin }.sorted { $0.timestamp < $1.timestamp }
        guard list.count >= 2 else { return (nil, nil) }
        var totalKm = 0.0
        var totalSocDrop = 0.0
        for i in 1..<list.count {
            let prev = list[i - 1]
            let curr = list[i]
            let dKm = curr.totalMileageKm - prev.totalMileageKm
            let dSoc = Double(prev.soc - curr.soc)
            if dKm > 0.5 && dKm < 250 && dSoc > 1 && dSoc <= 95 {
                totalKm += dKm
                totalSocDrop += dSoc
            }
        }
        guard totalKm >= 1.0, totalSocDrop >= 2.0 else { return (nil, nil) }
        let fullRange = totalKm / (totalSocDrop / 100.0)
        let whPerKm = (batterySpec.totalWh * (totalSocDrop / 100.0)) / totalKm
        return (whPerKm, fullRange)
    }

    private func persistEntries() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: entriesKey)
        }
    }
}
