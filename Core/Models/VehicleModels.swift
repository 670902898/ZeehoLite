import Foundation

/// 车辆基础信息与实时状态
struct Vehicle: Identifiable, Equatable {
    let vinNo: String
    var name: String
    var modelName: String
    var soc: Int
    var rangeKm: Int
    var voltage: Double?
    var current: Double?
    var powerW: Double?
    var batteryTempC: Double?
    var isOnline: Bool
    var isCharging: Bool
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
    /// 蓝牙钥匙云端认证材料（来自 vehicleHomePage）
    var bleEncryptValue: String?
    var bleAesKey: String?
    var bleDeviceName: String?
    var inductiveUnlock3Flag: Bool

    var id: String { vinNo }

    var vinSuffix: String {
        String(vinNo.suffix(6))
    }

    static func list(from response: [String: Any]) -> [Vehicle] {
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
            guard let vehicle = Vehicle(json: row) else { return nil }
            // 过滤官方演示用的模拟车辆
            let combined = "\(vehicle.name) \(vehicle.modelName)"
            if combined.contains("模拟") { return nil }
            return vehicle
        }
    }

    init?(json: [String: Any]) {
        guard let vin = JSONValue.string(json["vinNo"] ?? json["vin"] ?? json["vcu"]),
              !vin.isEmpty else { return nil }

        let vName = JSONValue.string(json["vehicleName"] ?? json["nickName"] ?? json["name"]) ?? ""
        let vType = JSONValue.string(json["vehicleType"] ?? json["modelName"] ?? json["carModel"]) ?? "极核车辆"

        self.vinNo = vin
        self.name = vName.isEmpty ? vType : vName
        self.modelName = vType
        self.soc = Int((JSONValue.double(json["bmssoc"] ?? json["soc"] ?? json["electricQuantity"]) ?? 0).rounded())
        self.rangeKm = Int((JSONValue.double(json["hmiRidableMile"] ?? json["vehicleRidableMile"] ?? json["ridableMileage"] ?? json["residualRange"]) ?? 0).rounded())
        self.voltage = JSONValue.double(json["voltage"] ?? json["bmsVoltage"] ?? json["batteryVoltage"])
        self.current = JSONValue.double(json["current"] ?? json["bmsCurrent"])
        self.powerW = JSONValue.double(json["power"])
        self.batteryTempC = JSONValue.double(json["batteryTemp"] ?? json["bmsTemp"] ?? json["temp"])

        let onlineRaw = (JSONValue.string(json["onlineStatus"] ?? json["online"]) ?? "").lowercased()
        self.isOnline = ["1", "true", "online", "on"].contains(onlineRaw)

        let chargeRaw = (JSONValue.string(json["chargeState"]) ?? "").trimmingCharacters(in: .whitespaces)
        self.isCharging = (chargeRaw == "1")

        self.chargeTimeString = JSONValue.string(json["chargeTimeString"])
        if let expect = JSONValue.double(json["expectFullTimeDescribe"]), expect > 0 {
            self.expectFullMinutes = Int(expect)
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
        // 服务端 1=已关锁/关机，0=已开锁/开机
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
        self.builtInTirePressure = json["builtInTirePressure"] as? Bool

        // 蓝牙认证材料可能位于顶层或子对象（bluetoothKey / airLock / inductiveUnlockInfo）
        let bleDict = (json["bluetoothKey"] as? [String: Any])
            ?? (json["inductiveUnlockInfo"] as? [String: Any])
            ?? (json["airLock"] as? [String: Any])
            ?? json
        self.bleEncryptValue = JSONValue.string(bleDict["encryptValue"] ?? json["encryptValue"])
        self.bleAesKey = JSONValue.string(bleDict["key"] ?? bleDict["aesKey"] ?? json["key"])
        self.bleDeviceName = JSONValue.string(bleDict["btName"] ?? bleDict["bluetoothName"] ?? json["btName"])
        let gen3Raw = (JSONValue.string(json["inductiveUnlocking3Flag"] ?? bleDict["inductiveUnlocking3Flag"]) ?? "").lowercased()
        self.inductiveUnlock3Flag = ["1", "true"].contains(gen3Raw) || (json["inductiveUnlocking3Flag"] as? Bool == true)
    }

    func merged(with detail: Vehicle) -> Vehicle {
        var copy = self
        if !detail.name.isEmpty { copy.name = detail.name }
        if !detail.modelName.isEmpty { copy.modelName = detail.modelName }
        if detail.soc > 0 { copy.soc = detail.soc }
        if detail.rangeKm > 0 { copy.rangeKm = detail.rangeKm }
        if let v = detail.voltage, v > 0 { copy.voltage = v }
        if let c = detail.current { copy.current = c }
        if let p = detail.powerW { copy.powerW = p }
        if let t = detail.batteryTempC { copy.batteryTempC = t }
        copy.isOnline = detail.isOnline
        copy.isCharging = detail.isCharging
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
        copy.bleEncryptValue = detail.bleEncryptValue ?? copy.bleEncryptValue
        copy.bleAesKey = detail.bleAesKey ?? copy.bleAesKey
        copy.bleDeviceName = detail.bleDeviceName ?? copy.bleDeviceName
        copy.inductiveUnlock3Flag = detail.inductiveUnlock3Flag || copy.inductiveUnlock3Flag
        return copy
    }

    /// 解析形如 "1h54min" 或 "35min" 的时长字符串为分钟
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

/// 电池详情（来自 batteryInfo/{vin}）
struct BatteryStatus: Equatable {
    var soc: Int?
    var voltage: Double?
    var current: Double?
    var powerW: Double?
    var tempC: Double?
    var isCharging: Bool?
    var rangeKm: Int?
    var totalKwh: Double?

    static func parse(_ data: [String: Any]) -> BatteryStatus {
        let voltage = JSONValue.double(data["voltage"] ?? data["bmsVoltage"] ?? data["batteryVoltage"] ?? data["totalVoltage"])
            .flatMap { ($0 > 0 && $0 <= 200) ? $0 : nil }
        let rawCurrent = JSONValue.double(data["current"] ?? data["bmsCurrent"] ?? data["batteryCurrent"])
        let rawPower = JSONValue.double(data["power"])

        // 校验自报电流与 电压×电流≈功率 的一致性（偏差超 5% 时按功率反推）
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

        let soc = JSONValue.double(data["bmssoc"] ?? data["soc"]).flatMap { (0...100).contains($0) ? Int($0.rounded()) : nil }
        let chargeCode = JSONValue.string(data["chargeState"])
        let isCharging = chargeCode.map { $0 == "1" }
        let temp = JSONValue.double(data["batteryTemp"] ?? data["bmsTemp"] ?? data["temp"] ?? data["temperature"])
        let range = JSONValue.double(data["hmiRidableMile"] ?? data["vehicleRidableMile"] ?? data["ridableMileage"]).map { Int($0.rounded()) }
        let totalKwh = JSONValue.double(data["totalPowerConsumption"] ?? data["totalKwh"])

        return BatteryStatus(
            soc: soc,
            voltage: voltage,
            current: correctedCurrent,
            powerW: correctedPower,
            tempC: temp,
            isCharging: isCharging,
            rangeKm: range,
            totalKwh: totalKwh
        )
    }
}

/// 胎压监测数据
struct TireStatus: Equatable {
    var frontBar: Double?
    var frontTempC: Double?
    var rearBar: Double?
    var rearTempC: Double?
    var updatedAt: Date = Date()

    var hasAnyValue: Bool {
        frontBar != nil || rearBar != nil
    }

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

/// 车辆设置项定义（对应 vehicleSetInfo & propertyOne/one）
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
    case soundSize
    case lowPower
    case motoPlay
}

struct VehicleSettingItem: Identifiable {
    let key: String
    let title: String
    let subtitle: String?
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
        VehicleSettingGroup(title: "骑行与安全", items: [
            VehicleSettingItem(
                key: "kineticEnergyRecovery", title: "动能回收", subtitle: "湿滑路面建议降低档位",
                cmd: "62", kind: .select([
                    .init(value: "0", label: "关闭"),
                    .init(value: "1", label: "标准"),
                    .init(value: "2", label: "增强")
                ]), readKeys: ["kineticEnergyRecovery"]
            ),
            VehicleSettingItem(
                key: "etcsTractionControl", title: "eTCS 牵引力控制", subtitle: "减少湿滑路面后轮打滑",
                cmd: "59", kind: .toggle, readKeys: ["tcsTractionControl", "etcsTractionControl"]
            ),
            VehicleSettingItem(
                key: "cruiseControlHold", title: "动态定速巡航", subtitle: "松开转把保持巡航车速",
                cmd: "64", kind: .toggle, readKeys: ["cruiseControlFunction", "cruiseMode"]
            ),
            VehicleSettingItem(
                key: "automaticParking", title: "自动驻车", subtitle: "长捏刹车保持车辆静止",
                cmd: "51", kind: .toggle, readKeys: ["automaticParking"]
            ),
            VehicleSettingItem(
                key: "emergencyBrakeFlash", title: "急刹双闪", subtitle: "急刹时自动闪烁警示灯",
                cmd: "107", kind: .toggle, readKeys: ["emergencyBrakeFlash"]
            )
        ]),
        VehicleSettingGroup(title: "解锁与感应", items: [
            VehicleSettingItem(
                key: "inductiveDistance", title: "感应解锁距离", subtitle: "蓝牙无感靠近灵敏度",
                cmd: "54", kind: .select([
                    .init(value: "1", label: "更近"),
                    .init(value: "3", label: "默认"),
                    .init(value: "5", label: "更远")
                ]), readKeys: ["inductiveDistance"]
            ),
            VehicleSettingItem(
                key: "passwordUnlocking", title: "密码解锁", subtitle: "允许在仪表输入密码解锁",
                cmd: "74", kind: .toggle, readKeys: ["passwordUnlocking"]
            ),
            VehicleSettingItem(
                key: "originNfc", title: "NFC 卡片钥匙", subtitle: "刷卡贴近仪表感应区解锁",
                cmd: "90", kind: .toggle, readKeys: ["originNfc"]
            ),
            VehicleSettingItem(
                key: "cushionSensor", title: "座垫感应", subtitle: "坐上座垫才允许挂挡骑行",
                cmd: "66", kind: .toggle, readKeys: ["cushionSensor", "ecushionSensor"]
            ),
            VehicleSettingItem(
                key: "edgeSupportSensing", title: "边撑感应", subtitle: "未收起边撑禁止骑行",
                cmd: "73", kind: .toggle, readKeys: ["edgeSupportSensing"]
            )
        ]),
        VehicleSettingGroup(title: "防盗与关机", items: [
            VehicleSettingItem(
                key: "inducedVibration", title: "震动防盗报警", subtitle: "驻车震动灵敏度",
                cmd: "61", kind: .select([
                    .init(value: "0", label: "微弱"),
                    .init(value: "1", label: "标准"),
                    .init(value: "2", label: "灵敏"),
                    .init(value: "3", label: "关闭")
                ]), readKeys: ["inducedVibration"]
            ),
            VehicleSettingItem(
                key: "automaticShutdown", title: "离车自动关机", subtitle: "离开车辆后延时关机",
                cmd: "32", kind: .toggle, readKeys: ["automaticShutdown"]
            ),
            VehicleSettingItem(
                key: "leaveOffTime", title: "离车关机时长", subtitle: "离开后等待多久断电",
                cmd: "33", kind: .select([
                    .init(value: "5", label: "5 秒"),
                    .init(value: "10", label: "10 秒"),
                    .init(value: "30", label: "30 秒"),
                    .init(value: "60", label: "60 秒")
                ]), readKeys: ["leaveOffTime"]
            ),
            VehicleSettingItem(
                key: "comeHomeWithYou", title: "伴我回家大灯", subtitle: "关机后延时关闭大灯",
                cmd: "56", kind: .toggle, readKeys: ["comeHomeWithYou"]
            )
        ]),
        VehicleSettingGroup(title: "仪表与电池", items: [
            VehicleSettingItem(
                key: "soundSize", title: "车辆提示音量", subtitle: "开机与锁车音效大小",
                cmd: "", kind: .select([
                    .init(value: "0", label: "静音"),
                    .init(value: "20", label: "20"),
                    .init(value: "40", label: "40"),
                    .init(value: "60", label: "60"),
                    .init(value: "80", label: "80"),
                    .init(value: "100", label: "100")
                ]), readKeys: ["soundEffectSetting.soundSize", "soundSize"], endpoint: .soundSize
            ),
            VehicleSettingItem(
                key: "lowPower", title: "低电量提醒阈值", subtitle: "低于设定比例提醒充电",
                cmd: "", kind: .select([
                    .init(value: "10", label: "10%"),
                    .init(value: "15", label: "15%"),
                    .init(value: "20", label: "20%"),
                    .init(value: "25", label: "25%"),
                    .init(value: "30", label: "30%")
                ]), readKeys: ["lowPower"], endpoint: .lowPower
            ),
            VehicleSettingItem(
                key: "motoPlay", title: "仪表投屏开关", subtitle: "允许手机 Wi-Fi 投屏到仪表",
                cmd: "", kind: .toggle, readKeys: ["motoPlay"], endpoint: .motoPlay
            )
        ])
    ]
}

/// 轻量 JSON 弱类型解析工具（过滤 CFBoolean，避免把 true/false 当成 1/0）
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
}
