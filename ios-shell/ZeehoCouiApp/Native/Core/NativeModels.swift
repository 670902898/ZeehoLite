import CoreLocation
import Foundation
import UIKit

/// 轻量 JSON 弱类型解析工具（严格区分 CFBoolean 与数值 NSNumber，避免 true/false 混作 1/0）
enum JSONValue {
    static func string(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed.isEmpty || trimmed == "<null>" || trimmed == "null") ? nil : trimmed
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        return nil
    }

    static func double(_ value: Any?) -> Double? {
        guard let value, !(value is NSNull) else { return nil }
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return num.doubleValue.isFinite ? num.doubleValue : nil
        }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let parsed = Double(trimmed), parsed.isFinite else { return nil }
            return parsed
        }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        guard let d = double(value) else { return nil }
        return Int(d.rounded())
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let value, !(value is NSNull) else { return nil }
        if let b = value as? Bool { return b }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return num.boolValue }
            return num.intValue != 0
        }
        if let s = string(value)?.lowercased() {
            if ["1", "true", "yes", "on"].contains(s) { return true }
            if ["0", "false", "no", "off"].contains(s) { return false }
        }
        return nil
    }
}

/// 跨并发 Task 安全传递只读 JSON 字典的 Sendable 包装（确保满足 Task<Success: Sendable, Failure> 约束）
struct SendableJSONBox: @unchecked Sendable {
    let value: [String: Any]?
}

/// 车辆完整模型（涵盖车况、定位、3D/2D 车模地址、双蓝牙 MAC 与加密材料、热点 Wi-Fi 等）
struct Vehicle: Identifiable, Equatable, Sendable {
    let vinNo: String
    var ownerAccountId: String
    var name: String
    var modelName: String
    var plateNo: String?
    var soc: Int
    var rangeKm: Double
    var voltage: Double?
    var current: Double?
    var powerW: Double?
    var batteryTempC: Double?
    var isOnline: Bool
    var isCharging: Bool
    var chargeStateCode: Int
    var chargeProgressPercent: Int?
    var chargeTimeString: String?
    var expectFullMinutes: Int?
    var isLocked: Bool
    var isSeatClosed: Bool?
    var totalMileageKm: Double
    var address: String?
    var latitude: Double?
    var longitude: Double?
    var builtInTirePressure: Bool?
    var vehiclePicUrl: String?
    var vehiclePic3dUrl: String?
    var wifiSsid: String?
    var wifiPassword: String?
    /// 蓝牙钥匙与双蓝牙配对材料
    var bleEncryptValue: String?
    var bleAesKey: String?
    var bleDeviceName: String?
    var bluetoothMac: String?
    var hmiBluetoothMac: String?
    var broadcastType: Int?
    var inductiveUnlock3Flag: Bool

    var id: String { "\(ownerAccountId):\(vinNo)" }
    var vinSuffix: String { String(vinNo.suffix(6)) }

    static func list(from response: [String: Any], ownerAccountId: String) -> [Vehicle] {
        let rows: [[String: Any]]
        if let arr = response["data"] as? [[String: Any]] {
            rows = arr
        } else if let dict = response["data"] as? [String: Any] {
            rows = (dict["list"] as? [[String: Any]])
                ?? (dict["records"] as? [[String: Any]])
                ?? (dict["vehicleList"] as? [[String: Any]])
                ?? []
        } else {
            rows = []
        }
        return rows.compactMap { row -> Vehicle? in
            guard let v = Vehicle(json: row, ownerAccountId: ownerAccountId) else { return nil }
            if "\(v.name) \(v.modelName)".contains("模拟") { return nil }
            return v
        }
    }

    init?(json: [String: Any], ownerAccountId: String = "") {
        guard let vin = JSONValue.string(json["vinNo"] ?? json["vin"] ?? json["vcu"]),
              !vin.isEmpty else { return nil }

        let vName = JSONValue.string(json["vehicleName"] ?? json["nickName"] ?? json["name"]) ?? ""
        let vType = JSONValue.string(json["vehicleType"] ?? json["modelName"] ?? json["carModel"]) ?? "AE3 Pro"

        self.vinNo = vin
        self.ownerAccountId = ownerAccountId
        self.name = vName.isEmpty ? vType : vName
        self.modelName = vType
        self.plateNo = JSONValue.string(json["licensePlate"] ?? json["plateNo"] ?? json["carNumber"])
        self.soc = Int((JSONValue.double(json["bmssoc"] ?? json["soc"] ?? json["electricQuantity"]) ?? 0).rounded())
        self.rangeKm = JSONValue.double(json["hmiRidableMile"] ?? json["vehicleRidableMile"] ?? json["ridableMileage"] ?? json["residualRange"]) ?? 0
        self.voltage = JSONValue.double(json["voltage"] ?? json["bmsVoltage"] ?? json["batteryVoltage"])
        self.current = JSONValue.double(json["current"] ?? json["bmsCurrent"])
        self.powerW = JSONValue.double(json["power"])
        self.batteryTempC = JSONValue.double(json["batteryTemp"] ?? json["bmsTemp"] ?? json["temp"])

        let onlineRaw = (JSONValue.string(json["onlineStatus"] ?? json["online"]) ?? "").lowercased()
        self.isOnline = ["1", "true", "online", "on"].contains(onlineRaw)

        let chargeRaw = (JSONValue.string(json["chargeState"] ?? json["chargeStatus"]) ?? "").trimmingCharacters(in: .whitespaces)
        let parsedChargeCode = Int(chargeRaw) ?? (chargeRaw.contains("充") && !chargeRaw.contains("未") ? 1 : 0)
        self.chargeStateCode = parsedChargeCode
        self.isCharging = (parsedChargeCode == 1)

        self.chargeTimeString = JSONValue.string(json["chargeTimeString"])
        if let expect = JSONValue.double(json["expectFullTimeDescribe"]), expect > 0 {
            self.expectFullMinutes = Int(expect.rounded())
        } else {
            self.expectFullMinutes = nil
        }
        if self.isCharging,
           let chargedMin = Self.parseDurationMinutes(self.chargeTimeString),
           let expect = self.expectFullMinutes, expect > 0, chargedMin > 0 {
            self.chargeProgressPercent = min(100, (chargedMin * 100 + expect / 2) / expect)
        } else {
            self.chargeProgressPercent = nil
        }

        let lockRaw = (JSONValue.string(json["headLockState"] ?? json["lockState"]) ?? "").lowercased()
        self.isLocked = lockRaw != "0" && lockRaw != "false" && lockRaw != "off"

        if let seatRaw = JSONValue.string(json["seatLockState"] ?? json["cushionState"])?.lowercased() {
            if ["1", "true", "on"].contains(seatRaw) { self.isSeatClosed = true }
            else if ["0", "false", "off"].contains(seatRaw) { self.isSeatClosed = false }
            else { self.isSeatClosed = nil }
        } else {
            self.isSeatClosed = nil
        }

        self.totalMileageKm = JSONValue.double(json["totalRideMile"] ?? json["totalMileage"] ?? json["odo"]) ?? 0
        self.address = JSONValue.string(json["address"] ?? json["locationAddress"] ?? json["posAddress"])
        self.latitude = JSONValue.double(json["latitude"] ?? json["lat"])
        self.longitude = JSONValue.double(json["longitude"] ?? json["lng"] ?? json["lon"])
        self.builtInTirePressure = JSONValue.bool(json["builtInTirePressure"])
        self.vehiclePicUrl = JSONValue.string(json["vehiclePicUrl"] ?? json["vehiclePic"] ?? json["carPic"] ?? json["modelImg"])
        self.vehiclePic3dUrl = JSONValue.string(json["vehiclePic3dUrl"] ?? json["vehicle3dUrl"] ?? json["model3dUrl"])
        self.wifiSsid = JSONValue.string(json["wifiSsid"] ?? json["wifiName"] ?? json["ssid"])
        self.wifiPassword = JSONValue.string(json["wifiPassword"] ?? json["wifiPwd"])

        let bleDict = (json["encryptInfo"] as? [String: Any])
            ?? (json["bluetoothKey"] as? [String: Any])
            ?? (json["inductiveUnlockInfo"] as? [String: Any])
            ?? (json["airLock"] as? [String: Any])
            ?? json
        self.bleEncryptValue = JSONValue.string(bleDict["encryptValue"] ?? json["encryptValue"])
        self.bleAesKey = JSONValue.string(bleDict["key"] ?? bleDict["aesKey"] ?? json["key"])
        self.bleDeviceName = JSONValue.string(bleDict["btName"] ?? bleDict["bluetoothName"] ?? json["btName"])
        self.bluetoothMac = JSONValue.string(json["bluetoothAddress"] ?? json["btMac"] ?? bleDict["bluetoothAddress"])
        self.hmiBluetoothMac = JSONValue.string(json["hmiBluetoothAddress"] ?? json["ble2Mac"] ?? bleDict["hmiBluetoothAddress"])
        self.broadcastType = JSONValue.int(json["broadcastType"] ?? bleDict["broadcastType"])
        self.inductiveUnlock3Flag = JSONValue.bool(json["inductiveUnlocking3Flag"] ?? bleDict["inductiveUnlocking3Flag"]) ?? false
    }

    func merged(with detail: Vehicle) -> Vehicle {
        var copy = self
        if !detail.name.isEmpty { copy.name = detail.name }
        if !detail.modelName.isEmpty { copy.modelName = detail.modelName }
        copy.plateNo = detail.plateNo ?? copy.plateNo
        if detail.soc >= 0 { copy.soc = detail.soc }
        if detail.rangeKm > 0 { copy.rangeKm = detail.rangeKm }
        if let v = detail.voltage, v > 0 { copy.voltage = v }
        if let c = detail.current { copy.current = c }
        if let p = detail.powerW { copy.powerW = p }
        if let t = detail.batteryTempC { copy.batteryTempC = t }
        copy.isOnline = detail.isOnline
        copy.isCharging = detail.isCharging
        copy.chargeStateCode = detail.chargeStateCode
        copy.chargeProgressPercent = detail.chargeProgressPercent ?? copy.chargeProgressPercent
        copy.chargeTimeString = detail.chargeTimeString ?? copy.chargeTimeString
        copy.expectFullMinutes = detail.expectFullMinutes ?? copy.expectFullMinutes
        copy.isLocked = detail.isLocked
        copy.isSeatClosed = detail.isSeatClosed ?? copy.isSeatClosed
        if detail.totalMileageKm > 0 { copy.totalMileageKm = detail.totalMileageKm }
        copy.address = detail.address ?? copy.address
        copy.latitude = detail.latitude ?? copy.latitude
        copy.longitude = detail.longitude ?? copy.longitude
        copy.builtInTirePressure = detail.builtInTirePressure ?? copy.builtInTirePressure
        copy.vehiclePicUrl = detail.vehiclePicUrl ?? copy.vehiclePicUrl
        copy.vehiclePic3dUrl = detail.vehiclePic3dUrl ?? copy.vehiclePic3dUrl
        copy.wifiSsid = detail.wifiSsid ?? copy.wifiSsid
        copy.wifiPassword = detail.wifiPassword ?? copy.wifiPassword
        copy.bleEncryptValue = detail.bleEncryptValue ?? copy.bleEncryptValue
        copy.bleAesKey = detail.bleAesKey ?? copy.bleAesKey
        copy.bleDeviceName = detail.bleDeviceName ?? copy.bleDeviceName
        copy.bluetoothMac = detail.bluetoothMac ?? copy.bluetoothMac
        copy.hmiBluetoothMac = detail.hmiBluetoothMac ?? copy.hmiBluetoothMac
        copy.broadcastType = detail.broadcastType ?? copy.broadcastType
        copy.inductiveUnlock3Flag = detail.inductiveUnlock3Flag || copy.inductiveUnlock3Flag
        return copy
    }

    static func parseDurationMinutes(_ text: String?) -> Int? {
        guard let text, !text.isEmpty else { return nil }
        let pattern = #"^(?:(\d+)\s*h)?\s*(\d+)\s*min$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        let hours: Int = {
            let r = match.range(at: 1)
            guard r.location != NSNotFound, let sr = Range(r, in: text) else { return 0 }
            return Int(text[sr]) ?? 0
        }()
        let minsRange = match.range(at: 2)
        guard minsRange.location != NSNotFound, let sr = Range(minsRange, in: text),
              let mins = Int(text[sr]) else { return nil }
        return hours * 60 + mins
    }
}

/// 云端电池详情（来自 batteryInfo/{vin}）
struct BatteryStatus: Equatable, Sendable {
    var soc: Int?
    var voltage: Double?
    var current: Double?
    var powerW: Double?
    var tempC: Double?
    var isCharging: Bool?
    var chargeStateCode: Int?
    var rangeKm: Double?
    var totalKwh: Double?

    static func parse(_ data: [String: Any]) -> BatteryStatus {
        let pack = (data["batteryInfoList"] as? [[String: Any]])?.first
        func field(_ key: String) -> Any? { data[key] ?? pack?[key] }

        let voltage = JSONValue.double(field("voltage") ?? field("bmsVoltage") ?? field("batteryVoltage") ?? field("totalVoltage"))
            .flatMap { ($0 > 0 && $0 <= 200) ? $0 : nil }
        let rawCurrent = JSONValue.double(field("current") ?? field("bmsCurrent") ?? field("batteryCurrent"))
        let rawPower = JSONValue.double(field("power"))

        let correctedCurrent: Double? = {
            guard let p = rawPower, abs(p) > 0, let v = voltage, v > 0 else { return rawCurrent }
            guard let c = rawCurrent else { return ((p / v) * 10).rounded() / 10 }
            if abs(v * c - p) > abs(p) * 0.05 { return ((p / v) * 10).rounded() / 10 }
            return c
        }()
        let correctedPower: Double? = {
            if let p = rawPower, abs(p) <= 30_000 { return p }
            guard let v = voltage, let c = correctedCurrent else { return nil }
            let val = v * c
            return abs(val) <= 30_000 ? val : nil
        }()

        let soc = JSONValue.double(field("bmssoc") ?? field("soc")).flatMap { (0...100).contains($0) ? Int($0.rounded()) : nil }
        let chargeCode = JSONValue.int(field("chargeState") ?? field("chargeStatus"))
        let isCharging = chargeCode.map { $0 == 1 }
        let temp = JSONValue.double(field("batteryTemp") ?? field("bmsTemp") ?? field("temp") ?? field("temperature"))
        let range = JSONValue.double(field("hmiRidableMile") ?? field("vehicleRidableMile") ?? field("ridableMileage"))
        let totalKwh = JSONValue.double(field("totalPowerConsumption") ?? field("totalKwh"))

        return BatteryStatus(
            soc: soc,
            voltage: voltage,
            current: correctedCurrent,
            powerW: correctedPower,
            tempC: temp,
            isCharging: isCharging,
            chargeStateCode: chargeCode,
            rangeKm: range,
            totalKwh: totalKwh
        )
    }
}

/// 胎压监测数据
struct TireStatus: Equatable, Sendable {
    var frontBar: Double?
    var frontTempC: Double?
    var rearBar: Double?
    var rearTempC: Double?
    var updatedAt: Date = Date()

    var hasAnyValue: Bool { frontBar != nil || rearBar != nil }

    static func parse(_ data: [String: Any]) -> TireStatus {
        var result = TireStatus()
        guard let rows = data["realTimeData"] as? [[String: Any]] else { return result }
        for row in rows {
            guard let pos = JSONValue.double(row["sensorPosition"]) else { continue }
            let pressure = JSONValue.double(row["tirePressure"]).flatMap { ($0 > 0 && $0 <= 20) ? $0 : nil }
            let temp = JSONValue.double(row["tireTemp"]).flatMap { ($0 >= -60 && $0 <= 200) ? $0 : nil }
            if pos == 1 {
                result.frontBar = pressure
                result.frontTempC = temp
            } else if pos == 2 {
                result.rearBar = pressure
                result.rearTempC = temp
            }
        }
        return result
    }
}

/// V2 滑块验证码内存实体
struct SliderCaptchaChallenge: Identifiable {
    let id: String
    let backgroundImage: UIImage
    let pieceImage: UIImage
    let sliderWidth: Int
    let sliderHeight: Int
    let pieceY: Int

    var maxLeft: Int { max(1, 720 - Int(pieceImage.size.width * pieceImage.scale)) }
}

struct SliderTrackSample {
    let type: String // "down" | "move" | "up"
    let x: Int
    let elapsedMs: Int64
}

/// 车辆设置项定义
struct VehicleSettingOption: Identifiable, Hashable {
    let value: String
    let label: String
    var id: String { value }
}

enum VehicleSettingKind {
    case toggle
    case select([VehicleSettingOption])
}

enum VehicleSettingEndpoint {
    case property
    case propertyTwo
    case soundSize
    case lowPower
    case lowPowerPhone
    case motoPlay
    case chargePower
}

struct VehicleSettingItem: Identifiable {
    let key: String
    let title: String
    let subtitle: String
    let icon: String
    let cmd: String
    var version: String = "v2"
    let kind: VehicleSettingKind
    let readKeys: [String]
    var endpoint: VehicleSettingEndpoint = .property

    var id: String { key }
}

struct VehicleSettingGroup: Identifiable {
    let title: String
    let items: [VehicleSettingItem]
    var id: String { title }

    static let catalog: [VehicleSettingGroup] = [
        VehicleSettingGroup(title: "骑行与主动安全", items: [
            VehicleSettingItem(
                key: "kineticEnergyRecovery", title: "动能回收", subtitle: "松把减速能量回收强度", icon: "bolt.arrow.clock",
                cmd: "62", kind: .select([
                    .init(value: "0", label: "关闭"),
                    .init(value: "1", label: "标准"),
                    .init(value: "2", label: "增强"),
                ]), readKeys: ["kineticEnergyRecovery"]
            ),
            VehicleSettingItem(
                key: "etcsTractionControl", title: "eTCS 牵引力控制", subtitle: "抑制湿滑路面后轮打滑", icon: "tirepressure",
                cmd: "59", kind: .toggle, readKeys: ["tcsTractionControl", "etcsTractionControl"]
            ),
            VehicleSettingItem(
                key: "slopeParking", title: "坡道驻车辅助", subtitle: "坡道刹停自动保持防溜车", icon: "triangle.righthalf.filled",
                cmd: "60", kind: .toggle, readKeys: ["slopeParking", "hillAssist"]
            ),
            VehicleSettingItem(
                key: "cushionSensor", title: "座垫落座感应", subtitle: "落座后方允许挂挡骑行", icon: "chair.lounge.fill",
                cmd: "66", kind: .toggle, readKeys: ["cushionSensor", "ecushionSensor"]
            ),
            VehicleSettingItem(
                key: "edgeSupportSensing", title: "边撑驻车感应", subtitle: "边撑放下时自动驻车断动力", icon: "parkingsign.circle",
                cmd: "73", kind: .toggle, readKeys: ["edgeSupportSensing"]
            ),
        ]),
        VehicleSettingGroup(title: "无感解锁与防盗", items: [
            VehicleSettingItem(
                key: "inductiveDistance", title: "蓝牙感应距离", subtitle: "无感靠近解锁/离车落锁灵敏度", icon: "dot.radiowaves.left.and.right",
                cmd: "54", kind: .select([
                    .init(value: "1", label: "更近"),
                    .init(value: "3", label: "标准"),
                    .init(value: "5", label: "更远"),
                ]), readKeys: ["inductiveDistance"]
            ),
            VehicleSettingItem(
                key: "passwordUnlocking", title: "仪表密码解锁", subtitle: "允许在仪表输入 PIN 码应急解锁", icon: "number.square",
                cmd: "74", kind: .toggle, readKeys: ["passwordUnlocking"]
            ),
            VehicleSettingItem(
                key: "originNfc", title: "NFC 刷卡解锁", subtitle: "NFC 卡片/手机贴近仪表解锁", icon: "wave.3.right.circle",
                cmd: "90", kind: .toggle, readKeys: ["originNfc"]
            ),
            VehicleSettingItem(
                key: "inducedVibration", title: "驻车震动报警", subtitle: "锁车状态下异动报警灵敏度", icon: "bell.and.waves.left.and.right",
                cmd: "61", kind: .select([
                    .init(value: "0", label: "微弱"),
                    .init(value: "1", label: "标准"),
                    .init(value: "2", label: "灵敏"),
                    .init(value: "3", label: "关闭"),
                ]), readKeys: ["inducedVibration"]
            ),
            VehicleSettingItem(
                key: "automaticShutdown", title: "离车自动关机", subtitle: "驻车无人操作后自动下电落锁", icon: "power.circle",
                cmd: "32", kind: .toggle, readKeys: ["automaticShutdown"]
            ),
            VehicleSettingItem(
                key: "leaveOffTime", title: "离车关机延时", subtitle: "离开后等待多久自动关机", icon: "timer",
                cmd: "33", kind: .select([
                    .init(value: "5", label: "5 秒"),
                    .init(value: "10", label: "10 秒"),
                    .init(value: "30", label: "30 秒"),
                    .init(value: "60", label: "60 秒"),
                ]), readKeys: ["leaveOffTime"]
            ),
        ]),
        VehicleSettingGroup(title: "仪表、声音与充电", items: [
            VehicleSettingItem(
                key: "soundSize", title: "车机提示音量", subtitle: "开关机、寻车与转向提示音量", icon: "speaker.wave.2.fill",
                cmd: "", kind: .select([
                    .init(value: "0", label: "静音"),
                    .init(value: "20", label: "20%"),
                    .init(value: "40", label: "40%"),
                    .init(value: "60", label: "60%"),
                    .init(value: "80", label: "80%"),
                    .init(value: "100", label: "100%"),
                ]), readKeys: ["soundEffectSetting.soundSize", "soundSize"], endpoint: .soundSize
            ),
            VehicleSettingItem(
                key: "lowPower", title: "低电量告警阈值", subtitle: "低于该百分比时触发充电提醒", icon: "battery.25",
                cmd: "", kind: .select([
                    .init(value: "10", label: "10%"),
                    .init(value: "15", label: "15%"),
                    .init(value: "20", label: "20%"),
                    .init(value: "25", label: "25%"),
                    .init(value: "30", label: "30%"),
                ]), readKeys: ["lowPower"], endpoint: .lowPower
            ),
            VehicleSettingItem(
                key: "motoPlay", title: "车机投屏接收开关", subtitle: "开启仪表 Wi-Fi 导航与屏幕投屏通道", icon: "airplayvideo",
                cmd: "", kind: .toggle, readKeys: ["motoPlay"], endpoint: .motoPlay
            ),
        ]),
    ]
}

/// 自定义驾驶模式（M1 / M2）参数
struct CustomDrivingModeProfile: Identifiable, Codable, Equatable, Sendable {
    var id: Int // 1 = M1, 2 = M2
    var name: String
    var enabled: Bool
    var maxSpeedKph: Int
    var throttleResponse: Int // 1..3 (柔和/标准/运动)
    var energyRecovery: Int   // 0..2 (关/标准/强)
    var torquePercent: Int    // 40..100

    static let defaultM1 = CustomDrivingModeProfile(id: 1, name: "M1 通勤模式", enabled: true, maxSpeedKph: 65, throttleResponse: 2, energyRecovery: 1, torquePercent: 80)
    static let defaultM2 = CustomDrivingModeProfile(id: 2, name: "M2 狂暴模式", enabled: false, maxSpeedKph: 85, throttleResponse: 3, energyRecovery: 2, torquePercent: 100)
}

/// NFC 钥匙卡条目
struct NfcCardItem: Identifiable, Equatable {
    let id: String
    var name: String
    var cardNo: String
    var statusText: String
}

/// 车辆共享成员条目
struct SharedMemberItem: Identifiable, Equatable {
    let id: String
    var phone: String
    var nickname: String
    var statusText: String
    var expireText: String
}

/// 消息通知条目
struct MessageItem: Identifiable, Equatable {
    let id: String
    var title: String
    var content: String
    var timeText: String
    var isRead: Bool
    var category: String
}

/// 自定义音效市场条目（解析 coui_audio_market.json）
struct AudioMarketItem: Identifiable, Codable, Equatable {
    let id: String
    let title: String
    let category: String
    let author: String
    let url: String
    let durationText: String
}

/// OTA 固件版本摘要
struct OtaVersionInfo: Equatable {
    var currentVersion: String = "—"
    var targetVersion: String?
    var releaseNotes: String = ""
    var hasUpdate: Bool = false
    var updatedAtText: String = ""
}

/// 轨迹坐标点
struct RideCoordinate: Codable, Equatable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double
    let speedKph: Double
    let timestamp: TimeInterval

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// 单次骑行行程
struct RideTrack: Identifiable, Equatable, Sendable {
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
    let rawTrajectory: String
    let points: [RideCoordinate]

    var hasRoute: Bool { points.count >= 2 }

    var startEpochMs: Int64? {
        if let firstTs = points.first?.timestamp, firstTs > 1_000_000_000 {
            return Int64(firstTs * 1000.0)
        }
        return Self.parseDateStringMs(startTimeText, dayHint: dayKey)
    }

    var endEpochMs: Int64? {
        if let lastTs = points.last?.timestamp, lastTs > 1_000_000_000 {
            return Int64(lastTs * 1000.0)
        }
        if let endText = endTimeText, let ms = Self.parseDateStringMs(endText, dayHint: dayKey) {
            return ms
        }
        if let start = startEpochMs, durationMinutes > 0 {
            return start + Int64(durationMinutes) * 60_000
        }
        return nil
    }

    var timeSpanTitle: String {
        let s = Self.extractHHmm(startTimeText)
        let e = endTimeText.map(Self.extractHHmm) ?? ""
        if !s.isEmpty && !e.isEmpty { return "\(s) – \(e)" }
        return s.isEmpty ? dayKey : s
    }

    var durationText: String {
        guard durationMinutes > 0 else { return "1min" }
        if durationMinutes < 60 { return "\(durationMinutes)min" }
        let h = durationMinutes / 60
        let m = durationMinutes % 60
        return m > 0 ? "\(h)h\(m)min" : "\(h)h"
    }

    private static func extractHHmm(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ts = Double(trimmed), ts > 1_000_000_000 {
            let secs = ts > 1e12 ? ts / 1000.0 : ts
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "HH:mm"
            return df.string(from: Date(timeIntervalSince1970: secs))
        }
        let parts = trimmed.split(separator: " ")
        let tail = parts.count >= 2 ? String(parts[1]) : trimmed
        if tail.contains(":") {
            let segs = tail.split(separator: ":")
            if segs.count >= 2 {
                return "\(segs[0]):\(segs[1])"
            }
        }
        return ""
    }

    private static func parseDateStringMs(_ raw: String, dayHint: String) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let ts = Double(trimmed), ts > 1_000_000_000 {
            return ts > 1e12 ? Int64(ts) : Int64(ts * 1000.0)
        }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        let normalized = trimmed.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "/", with: "-")
        for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            df.dateFormat = fmt
            if let d = df.date(from: normalized) {
                return Int64(d.timeIntervalSince1970 * 1000.0)
            }
        }
        let dayNorm = dayHint.replacingOccurrences(of: ".", with: "-")
        for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            df.dateFormat = fmt
            if let d = df.date(from: "\(dayNorm) \(normalized)") {
                return Int64(d.timeIntervalSince1970 * 1000.0)
            }
        }
        return nil
    }
}

/// 月度 / 单日骑行汇总
struct RideSummaryStats: Equatable, Sendable {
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

/// 签到与积分模型
struct SignInDayEntry: Identifiable, Equatable {
    let date: String
    let status: Int
    let score: Int
    var id: String { date }
    var isSigned: Bool { status == 1 }
}

struct SignInStatusInfo: Equatable {
    var signedToday: Bool = false
    var signCount: Int = 0
    var continueDays: Int = 0
    var totalSignCount: Int?
    var signPrizeDate: String?
    var lastTime: String?
    var days: [SignInDayEntry] = []

    static func todayString() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: Date())
    }

    static func currentMonthString() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM"
        return df.string(from: Date())
    }
}

struct PointsRecord: Identifiable, Equatable {
    let id: String
    let title: String
    let delta: Int
    let timeText: String
}

struct DailyTaskItem: Identifiable, Equatable {
    let code: String
    let name: String
    let pointsText: String
    let remarks: String
    let isDone: Bool
    var id: String { code }
}

struct PointsDashboard: Equatable {
    var totalPoints: Int = 0
    var signIn: SignInStatusInfo = SignInStatusInfo()
    var records: [PointsRecord] = []
    var tasks: [DailyTaskItem] = []
}
