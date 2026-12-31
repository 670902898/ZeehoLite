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
    var locationTimeText: String?
    var builtInTirePressure: Bool?
    var vehiclePicUrl: String?
    var vehiclePic3dUrl: String?
    var wifiAddressRaw: String?
    var wifiSsid: String?
    var wifiPassword: String?
    var wifiModelId: String?
    /// 蓝牙钥匙与双蓝牙配对材料
    var bleEncryptValue: String?
    var bleAesKey: String?
    var bleDeviceName: String?
    var bluetoothMac: String?
    var hmiBluetoothMac: String?
    var broadcastType: Int?
    var inductiveUnlock3Flag: Bool
    var inductiveUnlock2Flag: Bool = false
    var inductiveUnlock1Flag: Bool = false
    var isShared: Bool = false
    var greenContribution: String?
    var mmiWifiIp: String?
    /// 4G 信号格数（0–4）、中控小电池电量（%）、电池健康度（%）
    var signalLevel: Int?
    var centralBatterySoc: Int?
    var healthPercent: Int?

    var id: String { "\(ownerAccountId):\(vinNo)" }
    var vinSuffix: String { String(vinNo.suffix(6)) }
    var inductiveGeneration: Int {
        if inductiveUnlock3Flag { return 3 }
        if inductiveUnlock2Flag { return 2 }
        if inductiveUnlock1Flag { return 1 }
        return 0
    }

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

        self.totalMileageKm = JSONValue.double(
            json["totalRideMile"] ?? json["totalMileage"] ?? json["mileage"] ?? json["allMileage"] ?? json["odo"]
        ) ?? 0

        // 100% 对齐原版 ParkingLocation.kt：vehicleHomePageV2 的经纬度/地址优先位于嵌套 json["location"] 对象内
        let locDict = (json["location"] as? [String: Any])
            ?? (json["vehicleLocation"] as? [String: Any])
            ?? (json["gps"] as? [String: Any])
        self.address = JSONValue.string(
            json["address"]
                ?? locDict?["address"]
                ?? locDict?["locationAddress"]
                ?? locDict?["addressName"]
                ?? json["locationAddress"]
                ?? json["posAddress"]
        )
        self.latitude = JSONValue.double(
            locDict?["latitude"] ?? locDict?["lat"] ?? json["latitude"] ?? json["lat"]
        )
        self.longitude = JSONValue.double(
            locDict?["longitude"] ?? locDict?["lon"] ?? locDict?["lng"] ?? json["longitude"] ?? json["lng"] ?? json["lon"]
        )
        self.locationTimeText = JSONValue.string(
            locDict?["locationTime"] ?? locDict?["time"] ?? locDict?["gpsTime"] ?? json["locationTime"] ?? json["gpsTime"]
        )

        self.builtInTirePressure = JSONValue.bool(json["builtInTirePressure"])
        self.vehiclePicUrl = JSONValue.string(json["vehiclePicUrl"] ?? json["vehiclePic"] ?? json["carPic"] ?? json["modelImg"])
        self.vehiclePic3dUrl = JSONValue.string(json["vehiclePic3dUrl"] ?? json["vehicle3dUrl"] ?? json["model3dUrl"])

        // 100% 对齐原版 CastPairing.kt & AndroidMediaVisual.kt：从 wifiAddress 查询串自动解码车机热点 SSID 与密码
        let rawWifi = JSONValue.string(json["wifiAddress"])
        self.wifiAddressRaw = rawWifi
        let parsedWifi = Self.parseWifiAddress(rawWifi)
        self.wifiSsid = parsedWifi.ssid ?? JSONValue.string(json["wifiSsid"] ?? json["wifiName"] ?? json["ssid"])
        self.wifiPassword = parsedWifi.password ?? JSONValue.string(json["wifiPassword"] ?? json["wifiPwd"] ?? json["pwd"])
        self.wifiModelId = parsedWifi.modelId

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
        self.inductiveUnlock2Flag = JSONValue.bool(json["inductiveUnlocking2"] ?? bleDict["inductiveUnlocking2"]) ?? false
        self.inductiveUnlock1Flag = JSONValue.bool(json["inductiveUnlocking"] ?? bleDict["inductiveUnlocking"]) ?? false
        self.isShared = (JSONValue.bool(json["isShare"] ?? json["shared"]) ?? false)
            || (JSONValue.int(json["bindType"]) == 2)
        self.greenContribution = JSONValue.string(json["greenContribution"] ?? json["green"])
        self.mmiWifiIp = JSONValue.string(json["mmiWifiIp"])

        // 解析 iotProperties 方便读取 4G 信号格数、中控小电池电量与健康度
        let iotMap = Self.parseIotProperties(json["iotProperties"])
        self.signalLevel = Self.parseSignalBars(json: json, iot: iotMap)
        self.centralBatterySoc = Self.parseCentralBatterySoc(json: json, iot: iotMap)
        self.healthPercent = Self.parseHealthPercent(json: json, iot: iotMap)
    }

    private static func parseIotProperties(_ raw: Any?) -> [String: Any] {
        var map: [String: Any] = [:]
        if let list = raw as? [[String: Any]] {
            for item in list {
                if let key = JSONValue.string(item["identify"] ?? item["key"] ?? item["code"]) {
                    map[key.lowercased()] = item["value"] ?? item["val"]
                }
            }
        } else if let dict = raw as? [String: Any] {
            for (k, v) in dict {
                if let sub = v as? [String: Any] {
                    map[k.lowercased()] = sub["value"] ?? sub["val"] ?? v
                } else {
                    map[k.lowercased()] = v
                }
            }
        }
        return map
    }

    private static func parseSignalBars(json: [String: Any], iot: [String: Any]) -> Int? {
        func normalize(_ d: Double) -> Int? {
            guard d.isFinite else { return nil }
            let iv = Int(d.rounded())
            if (0...4).contains(iv) { return iv }
            if iv == 5 { return 4 }
            if (6...31).contains(iv) { return max(1, min(4, (iv + 6) / 7)) }
            if (32...100).contains(iv) { return max(1, min(4, (iv + 24) / 25)) }
            return nil
        }
        let keys = ["gsmRxLevel", "GSMRxLevel", "signalLevel", "signal", "gsmRxLevValue"]
        for k in keys {
            if let d = JSONValue.double(json[k] ?? iot[k.lowercased()]), let bars = normalize(d) {
                return bars
            }
        }
        return nil
    }

    private static func parseCentralBatterySoc(json: [String: Any], iot: [String: Any]) -> Int? {
        let keys = ["smallBatterySoc", "centralBatterySoc", "ecuBatterySoc", "tboxBatterySoc",
                    "controlBatterySoc", "backupBatterySoc", "centerBattery", "smallBattery",
                    "tboxBattery", "ecuBattery", "centralControlBattery"]
        for k in keys {
            if let d = JSONValue.double(json[k] ?? iot[k.lowercased()]), (0...100).contains(d) {
                return Int(d.rounded())
            }
        }
        return nil
    }

    private static func parseHealthPercent(json: [String: Any], iot: [String: Any]) -> Int? {
        let keys = ["soh", "batterySoh", "health", "batteryHealth"]
        for k in keys {
            if let d = JSONValue.double(json[k] ?? iot[k.lowercased()]), d > 0 && d <= 100 {
                return Int(d.rounded())
            }
        }
        return nil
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
        copy.locationTimeText = detail.locationTimeText ?? copy.locationTimeText
        copy.builtInTirePressure = detail.builtInTirePressure ?? copy.builtInTirePressure
        copy.vehiclePicUrl = detail.vehiclePicUrl ?? copy.vehiclePicUrl
        copy.vehiclePic3dUrl = detail.vehiclePic3dUrl ?? copy.vehiclePic3dUrl
        copy.wifiAddressRaw = detail.wifiAddressRaw ?? copy.wifiAddressRaw
        copy.wifiSsid = detail.wifiSsid ?? copy.wifiSsid
        copy.wifiPassword = detail.wifiPassword ?? copy.wifiPassword
        copy.wifiModelId = detail.wifiModelId ?? copy.wifiModelId
        copy.bleEncryptValue = detail.bleEncryptValue ?? copy.bleEncryptValue
        copy.bleAesKey = detail.bleAesKey ?? copy.bleAesKey
        copy.bleDeviceName = detail.bleDeviceName ?? copy.bleDeviceName
        copy.bluetoothMac = detail.bluetoothMac ?? copy.bluetoothMac
        copy.hmiBluetoothMac = detail.hmiBluetoothMac ?? copy.hmiBluetoothMac
        copy.broadcastType = detail.broadcastType ?? copy.broadcastType
        copy.inductiveUnlock3Flag = detail.inductiveUnlock3Flag || copy.inductiveUnlock3Flag
        copy.inductiveUnlock2Flag = detail.inductiveUnlock2Flag || copy.inductiveUnlock2Flag
        copy.inductiveUnlock1Flag = detail.inductiveUnlock1Flag || copy.inductiveUnlock1Flag
        copy.isShared = detail.isShared || copy.isShared
        copy.greenContribution = detail.greenContribution ?? copy.greenContribution
        copy.mmiWifiIp = detail.mmiWifiIp ?? copy.mmiWifiIp
        copy.signalLevel = detail.signalLevel ?? copy.signalLevel
        copy.centralBatterySoc = detail.centralBatterySoc ?? copy.centralBatterySoc
        copy.healthPercent = detail.healthPercent ?? copy.healthPercent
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

    /// 100% 复刻原版 CastPairing.kt：从 vehicleHomePageV2.wifiAddress 解码 ssid / pwd / modelid
    static func parseWifiAddress(_ raw: String?) -> (ssid: String?, password: String?, modelId: String?) {
        guard let raw else { return (nil, nil, nil) }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil, nil) }
        let queryPart: String = {
            if let qIdx = trimmed.firstIndex(of: "?") {
                return String(trimmed[trimmed.index(after: qIdx)...])
            }
            return trimmed
        }()
        var kv: [String: String] = [:]
        let separators = CharacterSet(charactersIn: "&;\n")
        for seg in queryPart.components(separatedBy: separators) {
            guard let eq = seg.firstIndex(of: "=") else { continue }
            let rawKey = String(seg[..<eq]).replacingOccurrences(of: "+", with: " ")
            let rawVal = String(seg[seg.index(after: eq)...]).replacingOccurrences(of: "+", with: " ")
            let k = (rawKey.removingPercentEncoding ?? rawKey).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let v = (rawVal.removingPercentEncoding ?? rawVal).trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty && !v.isEmpty { kv[k] = v }
        }
        let ssid = kv["ssid"] ?? kv["name"] ?? kv["wifissid"]
        let pwd = kv["pwd"] ?? kv["password"] ?? kv["pass"] ?? kv["psk"]
        let modelId = kv["modelid"] ?? kv["model_id"] ?? kv["channel"]
        return (ssid, pwd, modelId)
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
    var centralBatterySoc: Int?
    var healthPercent: Int?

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
        let centralSoc: Int? = {
            for k in ["smallBatterySoc", "centralBatterySoc", "ecuBatterySoc", "tboxBatterySoc", "controlBatterySoc", "backupBatterySoc", "smallBattery", "tboxBattery"] {
                if let d = JSONValue.double(field(k)), (0...100).contains(d) { return Int(d.rounded()) }
            }
            return nil
        }()
        let healthPct: Int? = {
            for k in ["soh", "batterySoh", "health", "batteryHealth"] {
                if let d = JSONValue.double(field(k)), d > 0 && d <= 100 { return Int(d.rounded()) }
            }
            return nil
        }()

        return BatteryStatus(
            soc: soc,
            voltage: voltage,
            current: correctedCurrent,
            powerW: correctedPower,
            tempC: temp,
            isCharging: isCharging,
            chargeStateCode: chargeCode,
            rangeKm: range,
            totalKwh: totalKwh,
            centralBatterySoc: centralSoc,
            healthPercent: healthPct
        )
    }
}

/// 胎压监测数据（含前后轮传感器 ID，供云端告警上下限读写）
struct TireStatus: Equatable, Sendable {
    var frontBar: Double?
    var frontTempC: Double?
    var frontSensorId: String?
    var rearBar: Double?
    var rearTempC: Double?
    var rearSensorId: String?
    var updatedAt: Date = Date()

    var hasAnyValue: Bool { frontBar != nil || rearBar != nil }

    static func parse(_ data: [String: Any]) -> TireStatus {
        var result = TireStatus()
        guard let rows = data["realTimeData"] as? [[String: Any]] else { return result }
        for row in rows {
            guard let pos = JSONValue.double(row["sensorPosition"]) else { continue }
            let pressure = JSONValue.double(row["tirePressure"]).flatMap { ($0 > 0 && $0 <= 20) ? $0 : nil }
            let temp = JSONValue.double(row["tireTemp"]).flatMap { ($0 >= -60 && $0 <= 200) ? $0 : nil }
            let sid = JSONValue.string(row["sensorId"])
            if pos == 1 {
                result.frontBar = pressure
                result.frontTempC = temp
                result.frontSensorId = sid
            } else if pos == 2 {
                result.rearBar = pressure
                result.rearTempC = temp
                result.rearSensorId = sid
            }
        }
        return result
    }
}

/// 胎压历史曲线采样点（来自 H5 /cfmotoserverapp/H5/vehicle/tire/statistics）
struct TireSamplePoint: Identifiable, Equatable, Sendable {
    let timeMs: Int64
    let value: Double
    var id: Int64 { timeMs }
}

struct TireWheelHistory: Identifiable, Equatable, Sendable {
    let position: Int // 1=前轮, 2=后轮
    var pressureBar: Double?
    var tempC: Double?
    var sensorId: String?
    var pressurePoints: [TireSamplePoint]
    var tempPoints: [TireSamplePoint]
    var id: Int { position }
    var title: String { position == 1 ? "前轮" : (position == 2 ? "后轮" : "传感器 \(position)") }
}

struct TireSensorThreshold: Equatable, Sendable {
    let sensorId: String
    let position: Int
    var safeMin: Double
    var safeMax: Double
    var optionalMin: Double
    var optionalMax: Double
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

/// 车辆设置项定义（100% 对齐原版 0.26.8 VehicleSettingsCatalog.kt 全部 10 大分组协议项）
struct VehicleSettingOption: Identifiable, Hashable, Sendable {
    let value: String
    let label: String
    var id: String { value }
}

enum VehicleSettingKind: Sendable {
    case toggle
    case select([VehicleSettingOption])
    case slider(min: Int, max: Int, step: Int, unit: String)
    case readOnly(unit: String)
}

enum VehicleSettingEndpoint: Sendable {
    case property
    case propertyTwo
    case maxSpeedPair      // 最高限速双写：0 -> 71/0；其它 -> 先 71/1 再 69/<速度>
    case easyReadyGo       // 便捷骑行：开 -> 63/1，关 -> 62/1
    case chargePower       // 充电功率：commond 45, version ""
    case soundSize
    case lowPower
    case lowPowerPhone
    case motoPlay
}

struct VehicleSettingItem: Identifiable, Sendable {
    let key: String
    let title: String
    let subtitle: String
    let icon: String
    let cmd: String
    var version: String = "v2"
    let kind: VehicleSettingKind
    let readKeys: [String]
    var gateKey: String? = nil
    var capabilityCodes: Set<String> = []
    var endpoint: VehicleSettingEndpoint = .property

    var id: String { key }
}

struct VehicleSettingGroup: Identifiable, Sendable {
    let title: String
    let items: [VehicleSettingItem]
    var id: String { title }

    static let buttonActionsLegacy: [VehicleSettingOption] = [
        .init(value: "31", label: "无操作"),
        .init(value: "1", label: "Hello 音效 1"),
        .init(value: "2", label: "Hello 音效 2"),
        .init(value: "3", label: "解锁坐垫"),
        .init(value: "4", label: "截图"),
        .init(value: "5", label: "TCS 设置"),
        .init(value: "6", label: "ACC 车距调节"),
        .init(value: "7", label: "切换信息组"),
        .init(value: "8", label: "解锁坐垫 (备用)"),
        .init(value: "9", label: "车辆音效静音"),
        .init(value: "10", label: "媒体音量静音"),
        .init(value: "11", label: "动能回收设置"),
        .init(value: "12", label: "BSD 灵敏度"),
        .init(value: "13", label: "FCW 预警灵敏度"),
        .init(value: "14", label: "RCW 预警灵敏度"),
        .init(value: "15", label: "导航"),
        .init(value: "16", label: "录屏"),
        .init(value: "17", label: "极速限制"),
        .init(value: "18", label: "熄屏"),
        .init(value: "19", label: "陡坡缓降强度"),
        .init(value: "20", label: "媒体音量调节"),
        .init(value: "21", label: "切换曲目"),
        .init(value: "28", label: "音乐播放/暂停"),
    ]

    static let buttonActionsGen3: [VehicleSettingOption] = [
        .init(value: "0", label: "无操作"),
        .init(value: "1", label: "Hello 音效"),
        .init(value: "7", label: "TCS 设置"),
        .init(value: "11", label: "媒体音量静音"),
        .init(value: "12", label: "车辆音效静音"),
        .init(value: "13", label: "动能回收设置"),
        .init(value: "18", label: "解锁座垫"),
        .init(value: "19", label: "陡坡缓降设置"),
    ]

    static func catalog(inductiveGen: Int = 3, chargePowerOptions: [ChargePowerOptionItem] = []) -> [VehicleSettingGroup] {
        let powerOpts: [VehicleSettingOption] = (chargePowerOptions.isEmpty
            ? ChargePowerOptionItem.defaultOptions
            : chargePowerOptions).map { opt in
            VehicleSettingOption(value: "\(opt.watts)", label: opt.watts == 1900 ? "无限制 (1900W)" : "\(opt.watts) W")
        }
        let btnOpts = inductiveGen == 3 ? buttonActionsGen3 : buttonActionsLegacy

        return [
            VehicleSettingGroup(title: "解锁与便捷骑行", items: [
                VehicleSettingItem(
                    key: "inductiveDistance", title: "蓝牙感应距离", subtitle: "无感靠近解锁 / 离车落锁灵敏度", icon: "dot.radiowaves.left.and.right",
                    cmd: "54", kind: .select([
                        .init(value: "1", label: "更近"),
                        .init(value: "3", label: "标准"),
                        .init(value: "5", label: "更远"),
                    ]), readKeys: ["inductiveDistance"], capabilityCodes: ["INDUCTIVE_UNLOCKING_2", "INDUCTIVE_UNLOCKING"]
                ),
                VehicleSettingItem(
                    key: "passwordUnlocking", title: "仪表密码解锁", subtitle: "允许在仪表输入 PIN 码应急解锁", icon: "number.square",
                    cmd: "74", kind: .toggle, readKeys: ["passwordUnlocking"], capabilityCodes: ["PASSWORD_UNLOCKING"]
                ),
                VehicleSettingItem(
                    key: "easyReadyGo", title: "便捷骑行 (Easy Ride)", subtitle: "自动开启高效起步与动能联动", icon: "figure.outdoor.cycle",
                    cmd: "63", kind: .toggle, readKeys: ["easyReadyGo"], capabilityCodes: ["EASY_RIDE", "QUICK_RIDE"], endpoint: .easyReadyGo
                ),
                VehicleSettingItem(
                    key: "easyReadyGoV2", title: "快速骑行独立开关", subtitle: "独立控制仪表快捷上电通道 (38)", icon: "bolt.circle",
                    cmd: "38", kind: .toggle, readKeys: ["easyReadyGo"], capabilityCodes: ["EASY_RIDE", "QUICK_RIDE"]
                ),
                VehicleSettingItem(
                    key: "cushionSensor", title: "座垫落座感应", subtitle: "落座后方允许挂挡骑行", icon: "chair.lounge.fill",
                    cmd: "66", kind: .toggle, readKeys: ["cushionSensor", "ecushionSensor"], capabilityCodes: ["E_CUSHION_SENSOR"]
                ),
                VehicleSettingItem(
                    key: "edgeSupportSensing", title: "边撑驻车感应", subtitle: "边撑放下时自动驻车断动力", icon: "parkingsign.circle",
                    cmd: "73", kind: .toggle, readKeys: ["edgeSupportSensing"], capabilityCodes: ["EDGE_SUPPORT_SENSING"]
                ),
            ]),
            VehicleSettingGroup(title: "骑行与主动安全", items: [
                VehicleSettingItem(
                    key: "etcsTractionControl", title: "eTCS 牵引力控制", subtitle: "抑制湿滑路面后轮打滑", icon: "tirepressure",
                    cmd: "59", kind: .toggle, readKeys: ["etcsTractionControl", "tcsTractionControl"], capabilityCodes: ["E_TCS_TRACTION_CONTROL", "TCS_TRACTION_CONTROL"]
                ),
                VehicleSettingItem(
                    key: "barkePower", title: "刹车助力 / 电子刹车", subtitle: "捏刹增强能量回收辅助制动", icon: "hand.raised.brakesignal",
                    cmd: "57", kind: .toggle, readKeys: ["barkePower", "brakePower"], capabilityCodes: ["BRAKE_POWER"]
                ),
                VehicleSettingItem(
                    key: "kineticEnergyRecovery", title: "动能回收", subtitle: "松把减速能量回收强度", icon: "bolt.arrow.clock",
                    cmd: "62", kind: .select([
                        .init(value: "0", label: "关闭"),
                        .init(value: "1", label: "标准"),
                        .init(value: "2", label: "增强"),
                    ]), readKeys: ["kineticEnergyRecovery"], capabilityCodes: ["KINETIC_ENERGY_RECOVERY"]
                ),
                VehicleSettingItem(
                    key: "maximumSpeed", title: "最高车速限制", subtitle: "限速保护开关与限速档位 (71+69)", icon: "speedometer",
                    cmd: "71", kind: .select([
                        .init(value: "0", label: "关闭限速"),
                        .init(value: "10", label: "10 km/h"),
                        .init(value: "15", label: "15 km/h"),
                        .init(value: "20", label: "20 km/h"),
                        .init(value: "25", label: "25 km/h"),
                    ]), readKeys: ["maximumSpeedLimit", "maximumSpeed"], gateKey: "maximumSpeed", capabilityCodes: ["MAXIMUM_SPEED"], endpoint: .maxSpeedPair
                ),
                VehicleSettingItem(
                    key: "cruiseControlHold", title: "定速巡航保持", subtitle: "长按巡航键保持当前车速巡航", icon: "gauge.with.dots.needle.67percent",
                    cmd: "64", kind: .toggle, readKeys: ["cruiseControlHold"], capabilityCodes: ["CRUISE_CONTROL_HOLD"]
                ),
                VehicleSettingItem(
                    key: "automaticParking", title: "自动坡道驻车", subtitle: "坡道刹停自动锁定防止溜车", icon: "triangle.righthalf.filled",
                    cmd: "51", kind: .toggle, readKeys: ["automaticParking", "slopeParking"], capabilityCodes: ["AUTOMATIC_PARKING_GO"]
                ),
                VehicleSettingItem(
                    key: "steepSlopeDescent", title: "陡坡缓降辅助", subtitle: "下陡坡自动限速控车 (109)", icon: "arrow.down.right.circle",
                    cmd: "109", kind: .toggle, readKeys: ["steepSlopeDescent"], capabilityCodes: ["STEEP_SLOPE_DESCENT"]
                ),
                VehicleSettingItem(
                    key: "nitro", title: "NITRO 氮气加速模式", subtitle: "短时爆发最高功率输出 (161)", icon: "flame.fill",
                    cmd: "161", kind: .toggle, readKeys: ["nitro"], capabilityCodes: ["NITRO"]
                ),
            ]),
            VehicleSettingGroup(title: "辅助驾驶与预警", items: [
                VehicleSettingItem(
                    key: "radarBsd", title: "BSD 盲区监测雷达", subtitle: "侧后方来车盲区雷达预警", icon: "sensor.tag.radiowaves.forward",
                    cmd: "81", kind: .select([
                        .init(value: "0", label: "关闭"),
                        .init(value: "1", label: "标准"),
                        .init(value: "2", label: "灵敏"),
                    ]), readKeys: ["radarBsd"], capabilityCodes: ["RADAR_BLIND_MONITOR"]
                ),
                VehicleSettingItem(
                    key: "radarRcw", title: "RCW 后向碰撞预警", subtitle: "后方快速逼近车辆警示", icon: "exclamationmark.triangle",
                    cmd: "82", kind: .select([
                        .init(value: "0", label: "关闭"),
                        .init(value: "1", label: "标准"),
                        .init(value: "2", label: "灵敏"),
                    ]), readKeys: ["radarRcw"], capabilityCodes: ["RADAR_RCW", "RADAR_BLIND_MONITOR"]
                ),
                VehicleSettingItem(
                    key: "laneAssist", title: "视觉辅助驾驶提示", subtitle: "车道偏离与视觉辅助告警", icon: "road.lanes",
                    cmd: "180", kind: .toggle, readKeys: ["driverAssistSetting.laneAssist"], capabilityCodes: ["VISUAL_ASSIST_DRIVING"]
                ),
                VehicleSettingItem(
                    key: "reverseImage", title: "倒车后视影像", subtitle: "切换倒车挡自动拉起后视画面", icon: "video.circle",
                    cmd: "181", kind: .toggle, readKeys: ["driverAssistSetting.reverseImage"], capabilityCodes: ["REVERSE_IMAGING"]
                ),
            ]),
            VehicleSettingGroup(title: "仪表显示与按键", items: [
                VehicleSettingItem(
                    key: "mileageUnit", title: "里程单位", subtitle: "公制 km / 英制 mile", icon: "ruler",
                    cmd: "2", kind: .select([
                        .init(value: "1", label: "公制 (km)"),
                        .init(value: "2", label: "英制 (mile)"),
                    ]), readKeys: ["mileageUnit"], capabilityCodes: ["INSTRUMENT_SETTING", "MILEAGE_UNIT"]
                ),
                VehicleSettingItem(
                    key: "temperatureUnit", title: "温度单位", subtitle: "摄氏度 °C / 华氏度 °F", icon: "thermometer.medium",
                    cmd: "3", kind: .select([
                        .init(value: "1", label: "摄氏度 (°C)"),
                        .init(value: "2", label: "华氏度 (°F)"),
                    ]), readKeys: ["temperatureUnit"], capabilityCodes: ["INSTRUMENT_SETTING", "TEMPERATURE_UNIT"]
                ),
                VehicleSettingItem(
                    key: "timeFormat", title: "仪表时间格式", subtitle: "12 小时制 / 24 小时制", icon: "clock",
                    cmd: "5", kind: .select([
                        .init(value: "1", label: "12 小时制"),
                        .init(value: "2", label: "24 小时制"),
                    ]), readKeys: ["timeFormat"], capabilityCodes: ["INSTRUMENT_SETTING", "TIME_FORMAT"]
                ),
                VehicleSettingItem(
                    key: "customButtonSingle", title: "自定义快捷键功能", subtitle: "车把自定义单键短按/长按动作 (142)", icon: "command.square",
                    cmd: "142", kind: .select(btnOpts), readKeys: ["customButtonSingle"], capabilityCodes: ["CUSTOM_KEY_SET"]
                ),
            ]),
            VehicleSettingGroup(title: "电池与充电管理", items: [
                VehicleSettingItem(
                    key: "precisionEndurance", title: "精准续航模式", subtitle: "由车机动态修正剩余续航", icon: "leaf.arrow.circlepath",
                    cmd: "55", version: "", kind: .toggle, readKeys: ["precisionEndurance"], capabilityCodes: ["PRECISION_ENDURANCE"]
                ),
                VehicleSettingItem(
                    key: "extendedRange", title: "低电量长续航保护", subtitle: "低电量自动柔和限制功率延长里程", icon: "battery.50percent",
                    cmd: "72", version: "", kind: .toggle, readKeys: ["extendedRange"], capabilityCodes: ["LOW_BATTERY_LONG_RANGE", "EXTENDED_RANGE"]
                ),
                VehicleSettingItem(
                    key: "chargePower", title: "充电功率限制", subtitle: "按车辆支持档位调节交流充电功率 (45)", icon: "bolt.fill",
                    cmd: "45", version: "", kind: .select(powerOpts), readKeys: ["chargingPower"], capabilityCodes: ["CHARGING_POWER_AE8", "CHARGING_POWER_STANDARD", "BATTERY_INFO_AND_SETTINGS"], endpoint: .chargePower
                ),
                VehicleSettingItem(
                    key: "lowPower", title: "低电量告警阈值", subtitle: "电量低于该百分比时推送提醒", icon: "battery.25",
                    cmd: "", kind: .slider(min: 10, max: 50, step: 5, unit: "%"), readKeys: ["lowPower"], capabilityCodes: ["LOW_BATTERY_WARN"], endpoint: .lowPower
                ),
                VehicleSettingItem(
                    key: "lowPowerPhoneReminder", title: "低电量电话提醒", subtitle: "07:00–21:00 低电自动语音电话通知", icon: "phone.badge.waveform",
                    cmd: "", kind: .toggle, readKeys: ["lowPowerPhoneReminder"], capabilityCodes: ["LOW_POWER_PHONE_REMIND"], endpoint: .lowPowerPhone
                ),
            ]),
            VehicleSettingGroup(title: "音效与灯效", items: [
                VehicleSettingItem(
                    key: "soundSize", title: "车机提示音量", subtitle: "开关机、寻车与转向提示音量 (0–100)", icon: "speaker.wave.2.fill",
                    cmd: "", kind: .slider(min: 0, max: 100, step: 10, unit: "%"), readKeys: ["soundEffectSetting.soundSize", "soundSize"], endpoint: .soundSize
                ),
                VehicleSettingItem(
                    key: "emergencyBrakeFlash", title: "紧急制动爆闪", subtitle: "急刹时尾灯自动高频爆闪警示后车", icon: "light.beacon.max",
                    cmd: "107", kind: .toggle, readKeys: ["emergencyBrakeFlash"], capabilityCodes: ["EMERGENCY_BRAKE_FLASH"]
                ),
                VehicleSettingItem(
                    key: "comeHomeWithYou", title: "伴我回家延时大灯", subtitle: "锁车后大灯延时熄灭照明", icon: "headlight.low.beam",
                    cmd: "56", kind: .toggle, readKeys: ["comeHomeWithYou"], capabilityCodes: ["COME_HOME_WITH_YOU"]
                ),
                VehicleSettingItem(
                    key: "comeHomeWithYouTime", title: "伴我回家照明时长", subtitle: "锁车后大灯持续点亮秒数", icon: "timer",
                    cmd: "58", kind: .select([
                        .init(value: "3", label: "3 秒"),
                        .init(value: "10", label: "10 秒"),
                        .init(value: "30", label: "30 秒"),
                        .init(value: "60", label: "60 秒"),
                        .init(value: "120", label: "120 秒"),
                        .init(value: "180", label: "180 秒"),
                    ]), readKeys: ["comeHomeWithYouTime"], capabilityCodes: ["COME_HOME_WITH_YOU"]
                ),
                VehicleSettingItem(
                    key: "lowBeamLight", title: "自动近光灯", subtitle: "暗光环境自动开启近光大灯", icon: "lightbulb.max",
                    cmd: "156", kind: .toggle, readKeys: ["lightEffectSetting.lowBeamLight"], capabilityCodes: ["LIGHTING_EFFECT"]
                ),
            ]),
            VehicleSettingGroup(title: "安防与自动关机", items: [
                VehicleSettingItem(
                    key: "inducedVibration", title: "驻车震动报警", subtitle: "锁车状态下异动报警灵敏度", icon: "bell.and.waves.left.and.right",
                    cmd: "61", kind: .select([
                        .init(value: "0", label: "微弱"),
                        .init(value: "1", label: "标准"),
                        .init(value: "2", label: "灵敏"),
                        .init(value: "3", label: "关闭"),
                    ]), readKeys: ["inducedVibration"], capabilityCodes: ["INDUCED_VIBRATION_GO"]
                ),
                VehicleSettingItem(
                    key: "automaticShutdown", title: "离车自动关机", subtitle: "离车无人操作后自动下电落锁", icon: "power.circle",
                    cmd: "32", kind: .toggle, readKeys: ["automaticShutdown"], capabilityCodes: ["AUTO_SHUTDOWN_TIME_GO"]
                ),
                VehicleSettingItem(
                    key: "leaveOffTime", title: "离车关机延时", subtitle: "离开车辆后等待自动关机秒数", icon: "hourglass",
                    cmd: "33", kind: .select([
                        .init(value: "3", label: "3 秒"),
                        .init(value: "5", label: "5 秒"),
                        .init(value: "10", label: "10 秒"),
                        .init(value: "30", label: "30 秒"),
                        .init(value: "60", label: "60 秒"),
                        .init(value: "120", label: "120 秒"),
                        .init(value: "180", label: "180 秒"),
                    ]), readKeys: ["leaveOffTime"], capabilityCodes: ["AUTO_SHUTDOWN_TIME_GO"]
                ),
                VehicleSettingItem(
                    key: "automaticShutdownSwitch", title: "驻车超时自动关机", subtitle: "原地通电久置自动断电防亏电", icon: "clock.badge.exclamationmark",
                    cmd: "103", kind: .toggle, readKeys: ["automaticShutdownSwitch"], capabilityCodes: ["AUTOMATIC_SHUTDOWN_TIMEOUT"]
                ),
                VehicleSettingItem(
                    key: "automaticShutdownTimeout", title: "超时关机时长", subtitle: "原地通电静止自动断电时间", icon: "timer.circle",
                    cmd: "108", kind: .select([
                        .init(value: "5", label: "5 分钟"),
                        .init(value: "10", label: "10 分钟"),
                        .init(value: "20", label: "20 分钟"),
                        .init(value: "30", label: "30 分钟"),
                        .init(value: "60", label: "60 分钟"),
                    ]), readKeys: ["automaticShutdownTimeout"], capabilityCodes: ["AUTOMATIC_SHUTDOWN_TIMEOUT"]
                ),
            ]),
        ]
    }
}

struct ChargePowerOptionItem: Identifiable, Equatable, Sendable {
    let watts: Int
    let gear: String
    var id: Int { watts }

    static let defaultOptions: [ChargePowerOptionItem] = {
        let watts = stride(from: 350, through: 1750, by: 100).map { $0 } + [1900]
        return watts.enumerated().map { idx, w in
            ChargePowerOptionItem(watts: w, gear: w == 1900 ? "0" : "\(idx + 1)")
        }
    }()
}

/// 车辆能力表（来自 /v1.0/app/cfmotoserverapp/vehicleSet/items）
struct VehicleCapabilities: Equatable, Sendable {
    var hasLoaded: Bool = false
    var supportedCodes: Set<String> = []
    var unsupportedCodes: Set<String> = []
    var supportsCustomDriveMode: Bool = true
    var customSpeedMin: Int = 15
    var customSpeedMax: Int = 90
    var modeSpeedRanges: [String: ClosedRange<Int>] = [:]

    func isSupported(_ codes: Set<String>) -> Bool? {
        guard hasLoaded, !codes.isEmpty else { return nil }
        if !codes.isDisjoint(with: supportedCodes) { return true }
        if !codes.isDisjoint(with: unsupportedCodes) { return false }
        return nil
    }
}

/// 原版 0.26.8 真实自定义驾驶模式协议模型（100% 对齐 CustomDriveModePolicy.kt）
enum DrivingModeCode: String, CaseIterable, Identifiable, Codable, Sendable {
    case assist = "ASSIST"
    case eco = "ECO"
    case street = "STREET"
    case sport = "SPORT"
    case customM1 = "CUSTOM_M1"
    case customM2 = "CUSTOM_M2"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .assist: return "助力推行 (ASSIST)"
        case .eco: return "节能模式 (ECO)"
        case .street: return "街道模式 (STREET)"
        case .sport: return "运动模式 (SPORT)"
        case .customM1: return "自定义 M1"
        case .customM2: return "自定义 M2"
        }
    }
    var isToggleable: Bool { self != .assist }
    var isCustom: Bool { self == .customM1 || self == .customM2 }
    var speedField: String? {
        switch self {
        case .eco: return "ecoMaxSpeed"
        case .street: return "streetMaxSpeed"
        case .sport: return "sportMaxSpeed"
        default: return nil
        }
    }
    var rideModelWire: String? {
        switch self {
        case .eco: return "eco"
        case .street: return "street"
        case .sport: return "sport"
        default: return nil
        }
    }
}

struct PowerCurvePoint: Codable, Equatable, Sendable {
    var throttle: Int // 1..10
    var output: Int   // 0..100
}

struct CustomDriveModeParam: Codable, Equatable, Sendable {
    var modeName: String
    var energyRecLevel: Int // 0..4
    var powerCurve: [PowerCurvePoint]
    var maxSpeed: Int
    var maxSpeedPercent: Int = 100
    var throttleSen: Int = 3 // 1(柔和) / 3(标准) / 5(运动)
    var eleBrake: Int = 1
    var tcs: Int = 1
    var eleTcs: Int = 1
    var abs: Int = 1
    var isSetParam: Int = 1

    static func defaultLinearCurve() -> [PowerCurvePoint] {
        (1...10).map { PowerCurvePoint(throttle: $0, output: $0 * 10) }
    }

    static func defaultParam(for mode: DrivingModeCode) -> CustomDriveModeParam {
        CustomDriveModeParam(
            modeName: mode == .customM1 ? "M1" : "M2",
            energyRecLevel: 2,
            powerCurve: defaultLinearCurve(),
            maxSpeed: 65,
            maxSpeedPercent: 100,
            throttleSen: 3,
            eleBrake: 1,
            tcs: 1,
            eleTcs: 1,
            abs: 1,
            isSetParam: 0
        )
    }

    mutating func updateCurvePoint(index: Int, rawOutput: Int) {
        guard powerCurve.indices.contains(index) else { return }
        let snapped = max(0, min(100, ((rawOutput + 5) / 10) * 10))
        powerCurve[index].output = snapped
        for i in 0..<index where powerCurve[i].output > snapped {
            powerCurve[i].output = snapped
        }
        for i in (index + 1)..<powerCurve.count where powerCurve[i].output < snapped {
            powerCurve[i].output = snapped
        }
    }
}

struct DrivingModeItem: Identifiable, Equatable, Sendable {
    var id: String { mode.rawValue }
    var serverId: String?
    var mode: DrivingModeCode
    var enabled: Bool
    var switchReported: Bool = true
    var param: CustomDriveModeParam?
    var modeMaxSpeed: Int?
}

/// 云端仪表壁纸条目（来自 /vehicle/wallpaper/pageVehicleWallpaper）
struct MeterWallpaperItem: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var thumbUrl: String
    var mainUrl: String
    var statusText: String
    var isCurrent: Bool
    var canApply: Bool
}

/// 官方仪表主题商城条目（来自 /app/theme/product/page，仅保留仪表侧 themeScope 1 或 3）
struct MeterThemeItem: Identifiable, Equatable, Sendable {
    let id: Int64
    var name: String
    var coverUrl: String
    var detailImages: [String]
    var summary: String
    var priceText: String
    var isFree: Bool
    var isPurchased: Bool
    var isInUse: Bool
    var isNew: Bool
    var source: Int // 1=商城 2=我的主题

    var canApply: Bool { isFree || isPurchased }
}

/// 云端自定义音效与 4 槽位动作条目（来自 /vehicleSet/customAudio/list）
struct CloudAudioActionSlot: Identifiable, Equatable, Sendable {
    let code: Int // 1..4
    var name: String
    var currentAudioId: String
    var currentAudioName: String
    var id: Int { code }
}

struct CloudAudioItem: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var audioUrl: String
    var nr: String
}

/// 4G 车联网服务到期状态（来自 /app/service/recharge/vehicle）
struct VehicleServiceStatus: Equatable, Sendable {
    var endDateText: String = ""
    var daysLeft: Int?
}

/// 历史 OTA 升级记录
struct OtaRecordItem: Identifiable, Equatable, Sendable {
    let id: String
    var version: String
    var timeText: String
    var statusText: String
    var notes: String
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

/// OTA 待升级或官方下发的固件包 / 模块升级项（例如「铅酸计量器升级」、仪表 MMI、ECU 等）
struct OtaPackageItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let version: String
    let notes: String
    let sizeBytes: Int64?
    let sourceLabel: String
}

/// OTA 固件版本摘要与升级历史
struct OtaVersionInfo: Equatable, Sendable {
    var currentVersion: String = "—"
    var targetVersion: String?
    var releaseNotes: String = ""
    var hasUpdate: Bool = false
    var redPointActive: Bool = false
    var updatedAtText: String = ""
    var availablePackages: [OtaPackageItem] = []
    var records: [OtaRecordItem] = []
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
            return ZeehoCloudClient.formatDate(Date(timeIntervalSince1970: secs), "HH:mm")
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
        let normalized = trimmed.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "/", with: "-")
        for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            if let d = ZeehoCloudClient.parseDate(normalized, fmt) {
                return Int64(d.timeIntervalSince1970 * 1000.0)
            }
        }
        let dayNorm = dayHint.replacingOccurrences(of: ".", with: "-")
        for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            if let d = ZeehoCloudClient.parseDate("\(dayNorm) \(normalized)", fmt) {
                return Int64(d.timeIntervalSince1970 * 1000.0)
            }
        }
        return nil
    }
}

/// 单日骑行日历汇总（来自 myRideInfo.rideRecordList）
struct RideDayRecord: Identifiable, Equatable, Sendable {
    let dateDash: String      // "yyyy-MM-dd"
    let dateDot: String       // "yyyy.MM.dd"
    var mileageKm: Double
    var durationMinutes: Int
    var maxSpeedKph: Double
    var accelTimes: Int
    var brakeTimes: Int
    var bendTimes: Int
    var id: String { dateDash }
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
    var monthDays: [RideDayRecord] = []
}

/// 签到与积分模型
struct SignInDayEntry: Identifiable, Equatable, Sendable {
    let date: String
    let status: Int
    let score: Int
    var id: String { date }
    var isSigned: Bool { status == 1 }
}

struct SignInStatusInfo: Equatable, Sendable {
    var signedToday: Bool = false
    var signCount: Int = 0
    var continueDays: Int = 0
    var totalSignCount: Int?
    var signPrizeDate: String?
    var lastTime: String?
    var days: [SignInDayEntry] = []

    static func todayString() -> String {
        ZeehoCloudClient.formatDate(Date(), "yyyy-MM-dd")
    }

    static func currentMonthString() -> String {
        ZeehoCloudClient.formatDate(Date(), "yyyy-MM")
    }
}

struct PointsRecord: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let delta: Int
    let timeText: String
}

struct DailyTaskItem: Identifiable, Equatable, Sendable {
    let code: String
    let name: String
    let pointsText: String
    let remarks: String
    let isDone: Bool
    let isActionable: Bool
    var id: String { code }
}

struct PointsDashboard: Equatable, Sendable {
    var totalPoints: Int = 0
    var integralUuid: String = ""
    var growthLevelName: String = ""
    var growthValue: Int = 0
    var badgeAcquiredCount: Int = 0
    var badgeTotalCount: Int = 0
    var signIn: SignInStatusInfo = SignInStatusInfo()
    var records: [PointsRecord] = []
    var tasks: [DailyTaskItem] = []
}
