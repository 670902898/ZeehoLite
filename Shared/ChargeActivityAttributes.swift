import Foundation

#if canImport(ActivityKit)
import ActivityKit

/// 充电实时活动（锁屏卡片 + 灵动岛）数据模型
@available(iOS 16.1, *)
public struct ChargeActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var title: String
        public var symbolName: String
        public var soc: Int
        public var powerW: Double?
        public var voltageV: Double?
        public var remainMinutes: Int?
        public var rangeKm: Int?
        public var startedAt: Date?

        public init(
            title: String = "充电中",
            symbolName: String = "bolt.fill",
            soc: Int,
            powerW: Double? = nil,
            voltageV: Double? = nil,
            remainMinutes: Int? = nil,
            rangeKm: Int? = nil,
            startedAt: Date? = nil
        ) {
            self.title = title
            self.symbolName = symbolName
            self.soc = soc
            self.powerW = powerW
            self.voltageV = voltageV
            self.remainMinutes = remainMinutes
            self.rangeKm = rangeKm
            self.startedAt = startedAt
        }

        public var socText: String { "\(max(0, min(100, soc)))%" }

        public var powerText: String {
            guard let p = powerW, abs(p) > 0.5 else { return "-- W" }
            return String(format: "%.0f W", abs(p))
        }

        public var voltageText: String {
            guard let v = voltageV, v > 0 else { return "" }
            return String(format: "%.1f V", v)
        }

        public var remainText: String {
            guard let mins = remainMinutes, mins > 0 else {
                if let km = rangeKm, km > 0 { return "续航 \(km) km" }
                return "正在估算"
            }
            if mins >= 60 {
                let h = mins / 60
                let m = mins % 60
                return m > 0 ? "约剩 \(h)时\(m)分" : "约剩 \(h)小时"
            }
            return "约剩 \(mins) 分钟"
        }
    }

    public var vehicleName: String
    public var vinSuffix: String

    public init(vehicleName: String, vinSuffix: String) {
        self.vehicleName = vehicleName
        self.vinSuffix = vinSuffix
    }
}
#endif
