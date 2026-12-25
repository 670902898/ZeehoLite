import Foundation

/// 跨进程（主 App ↔ 桌面小组件）共享车辆与签到快照
public struct VehicleSnapshot: Codable, Equatable, Sendable {
    public var updatedAt: Date
    public var vin: String
    public var vehicleName: String
    public var vehicleModel: String
    public var soc: Int
    public var rangeKm: Int
    public var voltage: Double?
    public var current: Double?
    public var powerW: Double?
    public var batteryTempC: Double?
    public var isOnline: Bool
    public var isCharging: Bool
    public var chargeProgressPercent: Int?
    public var chargeRemainMinutes: Int?
    public var isLocked: Bool?
    public var isSeatClosed: Bool?
    public var totalMileageKm: Double?
    public var todayMileageKm: Double?
    public var frontTireBar: Double?
    public var frontTireTempC: Double?
    public var rearTireBar: Double?
    public var rearTireTempC: Double?
    public var address: String?
    public var signedToday: Bool
    public var continueDays: Int
    public var totalIntegral: Int?

    public init(
        updatedAt: Date = Date(),
        vin: String = "",
        vehicleName: String = "ZeehoLite",
        vehicleModel: String = "AE3 Pro",
        soc: Int = 0,
        rangeKm: Int = 0,
        voltage: Double? = nil,
        current: Double? = nil,
        powerW: Double? = nil,
        batteryTempC: Double? = nil,
        isOnline: Bool = false,
        isCharging: Bool = false,
        chargeProgressPercent: Int? = nil,
        chargeRemainMinutes: Int? = nil,
        isLocked: Bool? = nil,
        isSeatClosed: Bool? = nil,
        totalMileageKm: Double? = nil,
        todayMileageKm: Double? = nil,
        frontTireBar: Double? = nil,
        frontTireTempC: Double? = nil,
        rearTireBar: Double? = nil,
        rearTireTempC: Double? = nil,
        address: String? = nil,
        signedToday: Bool = false,
        continueDays: Int = 0,
        totalIntegral: Int? = nil
    ) {
        self.updatedAt = updatedAt
        self.vin = vin
        self.vehicleName = vehicleName
        self.vehicleModel = vehicleModel
        self.soc = soc
        self.rangeKm = rangeKm
        self.voltage = voltage
        self.current = current
        self.powerW = powerW
        self.batteryTempC = batteryTempC
        self.isOnline = isOnline
        self.isCharging = isCharging
        self.chargeProgressPercent = chargeProgressPercent
        self.chargeRemainMinutes = chargeRemainMinutes
        self.isLocked = isLocked
        self.isSeatClosed = isSeatClosed
        self.totalMileageKm = totalMileageKm
        self.todayMileageKm = todayMileageKm
        self.frontTireBar = frontTireBar
        self.frontTireTempC = frontTireTempC
        self.rearTireBar = rearTireBar
        self.rearTireTempC = rearTireTempC
        self.address = address
        self.signedToday = signedToday
        self.continueDays = continueDays
        self.totalIntegral = totalIntegral
    }
}

/// 共享快照持久化读写（优先 App Group 容器，降级 UserDefaults）
public enum SharedSnapshotStore {
    private static let fileName = "zeeholite_widget_snapshot.json"
    private static let fallbackKey = "zeeholite.snapshot.fallback.v1"

    public static func save(_ snapshot: VehicleSnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }

        if let container = AppGroupResolver.containerURL() {
            let fileURL = container.appendingPathComponent(fileName)
            try? data.write(to: fileURL, options: [.atomic])
        }
        UserDefaults.standard.set(data, forKey: fallbackKey)
    }

    public static func load() -> VehicleSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let container = AppGroupResolver.containerURL() {
            let fileURL = container.appendingPathComponent(fileName)
            if let data = try? Data(contentsOf: fileURL),
               let snapshot = try? decoder.decode(VehicleSnapshot.self, from: data) {
                return snapshot
            }
        }
        if let data = UserDefaults.standard.data(forKey: fallbackKey),
           let snapshot = try? decoder.decode(VehicleSnapshot.self, from: data) {
            return snapshot
        }
        return nil
    }
}
