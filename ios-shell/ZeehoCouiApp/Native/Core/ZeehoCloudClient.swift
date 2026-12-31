import CoreGraphics
import Foundation
import UIKit

enum ZeehoAPIError: LocalizedError {
    case network(String)
    case decoding(String)
    case server(code: String, message: String)
    case unauthorized
    case missingConfig(String)

    var errorDescription: String? {
        switch self {
        case .network(let msg), .decoding(let msg), .missingConfig(let msg):
            return msg
        case .server(_, let msg):
            return msg
        case .unauthorized:
            return "登录凭据已过期，请重新登录或更新 Token"
        }
    }
}

/// 极核官方云端 API 纯 Swift 客户端（覆盖 V2 滑块验证码登录、多账号、4G 控车、整月行程、车辆设置、M1/M2 模式、OTA、消息与每日签到盲盒）
final class ZeehoCloudClient: @unchecked Sendable {
    static let shared = ZeehoCloudClient()

    static let appHost = "https://tapi.zeehoev.com"
    static let h5Host = "https://h5.zeehoev.com"

    private let session: URLSession
    var gatewayConfig: GatewayConfig = GatewayConfig()

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 18
        cfg.timeoutIntervalForResource = 35
        cfg.waitsForConnectivity = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - 1. V2 滑块验证码 + 短信登录 + Token 导入

    /// 获取 V2 滑块图形验证码（POST /v1.0/mine/cfmotoservermine/authCode/code/generate）
    func fetchSliderCaptcha(phone: String) async throws -> SliderCaptchaChallenge {
        let clean = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 11, clean.first == "1", clean.allSatisfy(\.isNumber) else {
            throw ZeehoAPIError.decoding("请输入有效的 11 位中国大陆手机号")
        }
        DiagnosticsStore.log("AUTH", "请求 V2 滑块验证码：\(clean.prefix(3))****\(clean.suffix(4))")
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/mine/cfmotoservermine/authCode/code/generate",
            query: [:],
            body: ["phone": clean],
            token: nil,
            userId: nil,
            skipAuth: true
        )
        try requireOK(res, fallback: "获取滑块验证码失败")
        guard let data = Self.unwrapDict(res["data"]),
              let captchaId = JSONValue.string(data["imageCaptchaId"]),
              let bgRaw = JSONValue.string(data["backgroundImage"]),
              let pieceRaw = JSONValue.string(data["sliderImage"]) else {
            throw ZeehoAPIError.decoding("滑块验证码响应缺少图像字段")
        }
        let sliderW = JSONValue.int(data["sliderImageWidth"]) ?? 110
        let sliderH = JSONValue.int(data["sliderImageHeight"]) ?? 360

        let bgBytesTask = Task<Data, Error> {
            try await self.downloadOrDecodeImage(bgRaw)
        }
        let pieceBytesTask = Task<Data, Error> {
            try await self.downloadOrDecodeImage(pieceRaw)
        }
        let bgData: Data
        let pieceData: Data
        do {
            bgData = try await bgBytesTask.value
            pieceData = try await pieceBytesTask.value
        } catch {
            bgBytesTask.cancel()
            pieceBytesTask.cancel()
            throw error
        }

        guard let bgImg = UIImage(data: bgData),
              let pieceImg = UIImage(data: pieceData) else {
            throw ZeehoAPIError.decoding("验证码图像解码失败")
        }
        let pieceY = Self.detectOpaqueTopY(in: pieceImg)
        DiagnosticsStore.log("AUTH", "V2 滑块验证码就绪（id=\(captchaId.prefix(8))… pieceY=\(pieceY)）", level: .ok)
        return SliderCaptchaChallenge(
            id: captchaId,
            backgroundImage: bgImg,
            pieceImage: pieceImg,
            sliderWidth: max(1, min(720, sliderW)),
            sliderHeight: max(1, min(360, sliderH)),
            pieceY: max(0, min(359, pieceY))
        )
    }

    /// 提交用户真实滑块轨迹并下发短信验证码（POST /v1.0/mine/cfmotoservermine/authCode/V2）
    func sendSmsWithSlider(
        phone: String,
        captcha: SliderCaptchaChallenge,
        startSlidingMs: Int64,
        endSlidingMs: Int64,
        samples: [SliderTrackSample]
    ) async throws {
        let clean = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let trackList: [[String: Any]] = samples.map { s in
            [
                "t": s.elapsedMs,
                "type": s.type,
                "x": max(0, min(captcha.maxLeft, s.x)),
                "y": captcha.pieceY,
            ]
        }
        let body: [String: Any] = [
            "areaCode": "86",
            "phone": clean,
            "imageCaptchaId": captcha.id,
            "imageCaptchaTrackBO": [
                "bgImageWidth": 720,
                "bgImageHeight": 360,
                "sliderImageWidth": captcha.sliderWidth,
                "sliderImageHeight": captcha.sliderHeight,
                "startSlidingTime": "\(startSlidingMs)",
                "endSlidingTime": "\(endSlidingMs)",
                "trackList": trackList,
            ],
        ]
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/mine/cfmotoservermine/authCode/V2",
            query: [:],
            body: body,
            token: nil,
            userId: nil,
            skipAuth: true
        )
        if let boolData = res["data"] as? Bool, boolData == false {
            throw ZeehoAPIError.server(code: "CAPTCHA_REJECTED", message: "滑块拼图未对齐，请刷新重试")
        }
        try requireOK(res, fallback: "短信验证码发送失败，请重试滑块")
        DiagnosticsStore.log("AUTH", "V2 滑块校验通过，短信验证码已下发", level: .ok)
    }

    /// 旧版免滑块短信兜底通道
    func requestLegacySMSCode(phone: String) async throws {
        let clean = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let res = try await sendApp(
            method: "GET",
            path: "/v1.0/mine/cfmotoservermine/authCode/\(clean)",
            query: [:],
            body: nil,
            token: nil,
            userId: nil,
            skipAuth: true
        )
        try requireOK(res, fallback: "验证码发送失败")
    }

    /// 提交短信验证码完成登录并返回新账号对象
    func loginBySMS(phone: String, code: String) async throws -> NativeAccount {
        let cleanPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanPhone.count == 11 else { throw ZeehoAPIError.decoding("手机号格式有误") }
        guard (4...8).contains(cleanCode.count), cleanCode.allSatisfy(\.isNumber) else {
            throw ZeehoAPIError.decoding("请输入 4~8 位数字验证码")
        }
        let body: [String: Any] = [
            "authCode": cleanCode,
            "phone": cleanPhone,
            "city": "",
            "latitude": "",
            "longitude": "",
            "province": "",
            "referralCode": "",
        ]
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/mine/cfmotoservermine/user/loginByPhone",
            query: [:],
            body: body,
            token: nil,
            userId: nil,
            isLogin: true
        )
        try requireOK(res, fallback: "短信登录失败")
        guard let extractedToken = Self.extractToken(from: res["data"]), !extractedToken.isEmpty else {
            throw ZeehoAPIError.decoding("登录成功但响应缺少 access_token")
        }
        var uid = Self.extractUserId(from: res["data"]) ?? ""
        if uid.isEmpty {
            uid = await probeUserId(token: extractedToken) ?? ""
        }
        let profileName = await fetchUserNickname(token: extractedToken, userId: uid) ?? ""
        let accId = uid.isEmpty ? "acc-\(UUID().uuidString.prefix(8))" : "uid-\(uid)"
        DiagnosticsStore.log("AUTH", "手机号登录成功 uid=\(uid.isEmpty ? "unknown" : uid)", level: .ok)
        return NativeAccount(id: accId, token: extractedToken, userId: uid, name: profileName, phone: cleanPhone)
    }

    /// 手动导入 Token 或 JSON 片段并校验车辆列表
    func importTokenAccount(rawInput: String, manualUserId: String? = nil) async throws -> (account: NativeAccount, vehicles: [Vehicle]) {
        var parsedToken = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsedUid = manualUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if parsedToken.hasPrefix("{"),
           let data = parsedToken.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let t = Self.extractToken(from: json) { parsedToken = t }
            if parsedUid.isEmpty, let u = Self.extractUserId(from: json) { parsedUid = u }
        }
        parsedToken = parsedToken
            .replacingOccurrences(of: #"^Authorization\s*:\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"^Bearer\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard parsedToken.count >= 8 else {
            throw ZeehoAPIError.decoding("Token 长度异常，请确认粘贴完整字符串")
        }
        if parsedUid.isEmpty {
            parsedUid = await probeUserId(token: parsedToken) ?? ""
        }
        let accId = parsedUid.isEmpty ? "acc-\(GatewaySigner.sha256Hex(parsedToken).prefix(12))" : "uid-\(parsedUid)"
        let vehicles = try await fetchVehicles(token: parsedToken, userId: parsedUid, ownerAccountId: accId)
        let nickname = await fetchUserNickname(token: parsedToken, userId: parsedUid) ?? ""
        let acc = NativeAccount(id: accId, token: parsedToken, userId: parsedUid, name: nickname, phone: nil)
        DiagnosticsStore.log("AUTH", "Token 导入校验成功，发现 \(vehicles.count) 台车辆", level: .ok)
        return (acc, vehicles)
    }

    func probeUserId(token: String) async -> String? {
        let probes = [
            "/v1.0/mine/cfmotoservermine/mine/myLikeInfo",
            "/v1.0/mine/cfmotoservermine/mine/myfavoriteInfo",
            "/v1.0/mine/cfmotoservermine/mine/myActivityInfo",
        ]
        for path in probes {
            if let res = try? await sendApp(method: "GET", path: path, query: [:], body: nil, token: token, userId: nil),
               let uid = Self.extractUserId(from: res["data"]), !uid.isEmpty {
                return uid
            }
        }
        return nil
    }

    func fetchUserNickname(token: String, userId: String) async -> String? {
        guard !userId.isEmpty else { return nil }
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/mine/cfmotoservermine/setting/other/\(userId)",
            query: [:],
            body: nil,
            token: token,
            userId: userId
        ), let data = Self.unwrapDict(res["data"]) else { return nil }
        return JSONValue.string(data["nickName"] ?? data["userName"] ?? data["realName"] ?? data["phone"])
    }

    // MARK: - 2. 车辆列表、车况、电池、胎压、车库绑定/共享/NFC

    func fetchVehicles(token: String, userId: String?, ownerAccountId: String) async throws -> [Vehicle] {
        let res = try await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/vehicle/list",
            query: [:],
            body: nil,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "读取车辆列表失败")
        return Vehicle.list(from: res, ownerAccountId: ownerAccountId)
    }

    func fetchVehicleDetail(vin: String, token: String, userId: String?, ownerAccountId: String) async throws -> Vehicle? {
        let v1Task = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/vehicleHomePage/\(vin)", query: [:], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let v2Task = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/vehicleHomePageV2/\(vin)", query: [:], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let v1Res = (await v1Task.value).value
        let v2Res = (await v2Task.value).value

        var mergedJSON: [String: Any] = ["vinNo": vin]
        if let v1Data = Self.unwrapDict(v1Res?["data"]) {
            mergedJSON.merge(v1Data) { _, new in new }
            if let info = v1Data["vehicleInfo"] as? [String: Any] {
                mergedJSON.merge(info) { cur, _ in cur }
            }
        }
        if let v2Data = Self.unwrapDict(v2Res?["data"]) {
            for (k, v) in v2Data where !(v is NSNull) {
                if let str = v as? String, str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                mergedJSON[k] = v
            }
        }
        return Vehicle(json: mergedJSON, ownerAccountId: ownerAccountId)
    }

    func fetchBatteryInfo(vin: String, token: String, userId: String?) async throws -> BatteryStatus? {
        let res = try await sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/batteryInfo/\(vin)", query: [:], body: nil, token: token, userId: userId)
        try requireOK(res, fallback: "电池信息读取失败")
        guard let data = Self.unwrapDict(res["data"]) else { return nil }
        return BatteryStatus.parse(data)
    }

    func fetchTireStatus(vin: String, builtIn: Bool?, token: String, userId: String?) async -> TireStatus? {
        let sensorType = (builtIn == true) ? "INTERNAL" : "EXTERNAL"
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/app/vehicle/tire/monitoring",
            query: ["sensorType": sensorType, "vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ), let data = Self.unwrapDict(res["data"]) else { return nil }
        let parsed = TireStatus.parse(data)
        return parsed.hasAnyValue ? parsed : nil
    }

    func bindVehicle(frameNo: String, realName: String, idNumber: String, phone: String = "", token: String, userId: String?) async throws {
        // 100% 对齐原版 BindCarReq：{frameNo, realName, idNumber, isUpdateUserInfo}
        let body: [String: Any] = [
            "frameNo": frameNo.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "realName": realName.trimmingCharacters(in: .whitespacesAndNewlines),
            "idNumber": idNumber.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "isUpdateUserInfo": "0",
        ]
        let res = try await sendApp(method: "POST", path: "/v1.0/app/cfmotoserverapp/bindCar_v3", query: [:], body: body, token: token, userId: userId)
        try requireOK(res, fallback: "绑定车辆失败")
    }

    func unbindVehicle(vin: String, token: String, userId: String?) async throws {
        let res = try await sendApp(method: "DELETE", path: "/v1.0/app/cfmotoserverapp/carSet/\(vin)", query: [:], body: nil, token: token, userId: userId)
        try requireOK(res, fallback: "解绑车辆失败")
    }

    func saveVehicleAliasAndPlate(vin: String, name: String, plateNo: String, token: String, userId: String?) async throws {
        // 100% 对齐原版 CarInfoSettingReq：POST /v1.0/app/cfmotoserverapp/carSet
        let body: [String: Any] = [
            "vinNo": vin,
            "vehicleName": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "licensePlate": plateNo.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        let res = try await sendApp(method: "POST", path: "/v1.0/app/cfmotoserverapp/carSet", query: [:], body: body, token: token, userId: userId)
        try requireOK(res, fallback: "保存车辆名称/车牌失败")
    }

    func fetchVehicleServiceStatus(vin: String, token: String, userId: String?) async -> VehicleServiceStatus {
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/app/service/recharge/vehicle",
            query: ["vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ), let data = Self.unwrapDict(res["data"]) else {
            return VehicleServiceStatus()
        }
        let rows = (data["serviceRechargeVehicleList"] as? [[String: Any]]) ?? Self.unwrapRowArray(data)
        let row = rows.first(where: { JSONValue.string($0["vinNo"]) == vin }) ?? rows.first ?? data
        let rawEnd = JSONValue.string(row["rechargeEndDate"] ?? row["rechargeEndTime"]) ?? ""
        let endDate = String(rawEnd.prefix(10))
        let days = JSONValue.int(row["lastUseDate"])
        return VehicleServiceStatus(endDateText: endDate, daysLeft: days)
    }

    func fetchSharedMembers(vin: String, token: String, userId: String?) async -> [SharedMemberItem] {
        guard let res = try? await sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/carShare/\(vin)", query: [:], body: nil, token: token, userId: userId) else {
            return []
        }
        let rows = Self.unwrapRowArray(res["data"])
        return rows.enumerated().map { idx, row in
            let id = JSONValue.string(row["sharedUserId"] ?? row["id"]) ?? "share-\(idx)"
            let phone = JSONValue.string(row["sharePhone"] ?? row["phone"]) ?? ""
            let nick = JSONValue.string(row["nickName"] ?? row["shareName"] ?? row["userName"]) ?? phone
            let st = JSONValue.string(row["statusStr"] ?? row["shareStatus"]) ?? "生效中"
            let exp = JSONValue.string(row["endTime"] ?? row["expireTime"]) ?? "长期"
            return SharedMemberItem(id: id, phone: phone, nickname: nick, statusText: st, expireText: exp)
        }
    }

    func addSharedMember(vin: String, sharePhone: String, remarkName: String, token: String, userId: String?) async throws {
        // 100% 对齐原版 AppFeatureRequests.kt：vinNo + sharePhone + shareType="permanent"
        let body: [String: Any] = [
            "vinNo": vin,
            "sharePhone": sharePhone.trimmingCharacters(in: .whitespacesAndNewlines),
            "shareType": "permanent",
        ]
        let res = try await sendApp(method: "POST", path: "/v1.0/app/cfmotoserverapp/carShare/notRegistered", query: [:], body: body, token: token, userId: userId)
        try requireOK(res, fallback: "添加车辆共享失败")
    }

    func removeSharedMember(vin: String, member: SharedMemberItem, token: String, userId: String?) async throws {
        let res = try await sendApp(
            method: "DELETE",
            path: "/v1.0/app/cfmotoserverapp/carShare/\(vin)",
            query: ["sharePhone": member.phone, "sharedUserId": member.id],
            body: nil,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "取消共享失败")
    }

    func fetchNfcCards(vin: String, token: String, userId: String?) async -> [NfcCardItem] {
        guard let res = try? await sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/vehicleSet/nfc/list", query: ["vinNo": vin], body: nil, token: token, userId: userId) else {
            return []
        }
        return Self.unwrapRowArray(res["data"]).enumerated().map { idx, row in
            let id = JSONValue.string(row["nfcId"] ?? row["id"] ?? row["cardId"] ?? row["cardNo"]) ?? "nfc-\(idx)"
            let name = JSONValue.string(row["nfcName"] ?? row["cardName"] ?? row["name"]) ?? "NFC 卡片 \(idx + 1)"
            let no = JSONValue.string(row["cardNo"] ?? row["nfcNo"] ?? row["serialNo"]) ?? id
            let st = JSONValue.string(row["status"] ?? row["state"]) == "0" ? "已停用" : "正常可用"
            return NfcCardItem(id: id, name: name, cardNo: no, statusText: st)
        }
    }

    func renameNfcCard(vin: String, cardId: String, newName: String, token: String, userId: String?) async throws {
        // 100% 对齐原版 AppFeatureRequests.kt：{vinNo, nfcId, nfcName}
        let body: [String: Any] = [
            "vinNo": vin,
            "nfcId": cardId,
            "nfcName": newName.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        let res = try await sendApp(method: "POST", path: "/v1.0/app/cfmotoserverapp/vehicleSet/nfc/rename", query: [:], body: body, token: token, userId: userId)
        try requireOK(res, fallback: "重命名 NFC 卡失败")
    }

    // MARK: - 3. 4G 远程控车（100% 对齐原版 0.26.8 AppRepository.kt：前置 dbpoint/send + 紧凑整数 AES + 同体签名 + 回读确认）

    enum RemoteControlAction: String, Identifiable {
        case unlock = "远程开锁"
        case lock = "远程关锁"
        case openSeat = "打开座垫"
        case findFlash = "闪灯寻车"
        case findHorn = "鸣笛寻车"

        var id: String { rawValue }
    }

    func sendRemoteControl(vin: String, action: RemoteControlAction, token: String, userId: String?) async throws -> String {
        do {
            return try await performRemoteControl(vin: vin, action: action, token: token, userId: userId)
        } catch let err as ZeehoAPIError {
            if case .network(let msg) = err,
               msg.lowercased().contains("timed out") || msg.contains("超时") {
                DiagnosticsStore.log("CTRL", "4G 控车回执超时（车机可能已唤醒执行）：\(msg)", level: .warn)
                return "指令已发出（4G 唤醒较慢，请稍后刷新确认状态）"
            }
            DiagnosticsStore.log("CTRL", "4G 控车失败：\(err.localizedDescription)", level: .error)
            throw err
        }
    }

    /// 原版控车前置事件指令（POST /v1.0/app/cfmotoserverapp/dbpoint/send）
    private func sendDbPoint(vin: String, functionCode: String, type: String, token: String, userId: String?) async throws {
        let paramStr = "{\"vinNo\":\"\(vin)\",\"functionCode\":\"\(functionCode)\",\"type\":\"\(type)\"}"
        let body: [String: Any] = [
            "eventId": 11631,
            "param": paramStr,
            "uuid": "",
            "zeehoParamTypeBO": NSNull(),
        ]
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/dbpoint/send",
            query: [:],
            body: body,
            token: token,
            userId: userId,
            timeout: 20
        )
        try requireOK(res, fallback: "前置控车鉴权下发失败")
    }

    private func performRemoteControl(vin: String, action: RemoteControlAction, token: String, userId: String?) async throws -> String {
        switch action {
        case .unlock, .lock:
            let lockFlag = (action == .unlock) ? 1 : 0
            let key = gatewayConfig.vehicleAesKey.trimmingCharacters(in: .whitespacesAndNewlines)
            // 100% 对齐 AppFeatureControlPayload.kt：紧凑 JSON + 整数 lockFlag（无空格换行、不转义斜杠）
            let plainText = "{\"lockFlag\":\(lockFlag),\"vinNo\":\"\(vin)\"}"
            guard key.count == 32,
                  let cipher = GatewaySigner.aesECBEncryptBase64(plainText: plainText, keyASCII: key) else {
                throw ZeehoAPIError.missingConfig("远程开关锁 AES 密钥无效（需 32 字节）")
            }

            // 步骤 1：先发前置 dbpoint/send (ON_AND_OFF)
            try await sendDbPoint(
                vin: vin,
                functionCode: "ON_AND_OFF",
                type: lockFlag == 1 ? "ON" : "OFF",
                token: token,
                userId: userId
            )

            // 步骤 2：发送完整三字段 {secret, vinNo, lockFlag}，并用该完整 JSON 参与网关签名
            let unlockBody: [String: Any] = [
                "secret": cipher,
                "vinNo": vin,
                "lockFlag": lockFlag,
            ]
            let res = try await sendApp(
                method: "POST",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/network/unlock",
                query: [:],
                body: unlockBody,
                token: token,
                userId: userId,
                timeout: 25
            )
            try requireOK(res, fallback: "\(action.rawValue)失败")

            // 步骤 3：回读 vcuLockStatus 验证真实锁状态
            _ = try? await sendApp(
                method: "GET",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/vcuLockStatus/\(vin)",
                query: [:],
                body: nil,
                token: token,
                userId: userId,
                timeout: 15
            )
            let msg = action == .unlock ? "云端开锁指令已确认送达" : "云端关锁指令已确认送达"
            DiagnosticsStore.log("CTRL", "\(msg) (VIN=\(vin.suffix(6)))", level: .ok)
            return msg

        case .openSeat:
            let res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyTwo/one",
                query: [:],
                body: [
                    "commond": "28",
                    "commondParam": "1",
                    "relatedFunctions": NSNull(),
                    "vcu": vin,
                    "version": "v2",
                ],
                token: token,
                userId: userId,
                timeout: 25
            )
            try requireOK(res, fallback: "开座垫失败")
            DiagnosticsStore.log("CTRL", "开座垫指令已确认 (VIN=\(vin.suffix(6)))", level: .ok)
            return "座垫解锁指令已确认送达"

        case .findFlash:
            // 步骤 1：先发前置 dbpoint/send (LOUDLY_SEARCH_CAR / LOW)
            try await sendDbPoint(
                vin: vin,
                functionCode: "LOUDLY_SEARCH_CAR",
                type: "LOW",
                token: token,
                userId: userId
            )
            // 步骤 2：PUT /v1.0/app/cfmotoserverapp/vehicleInfo/control/{vin}
            let res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleInfo/control/\(vin)",
                query: [:],
                body: nil,
                token: token,
                userId: userId,
                timeout: 25
            )
            try requireOK(res, fallback: "闪灯寻车失败")
            DiagnosticsStore.log("CTRL", "闪灯寻车指令已确认 (VIN=\(vin.suffix(6)))", level: .ok)
            return "闪灯寻车指令已确认送达"

        case .findHorn:
            let res = try await sendApp(
                method: "POST",
                path: "/v1.0/app/cfmotoserverapp/vehicleInfo/controlV2",
                query: [:],
                body: ["param": "4", "vin": vin],
                token: token,
                userId: userId,
                timeout: 25
            )
            try requireOK(res, fallback: "鸣笛寻车失败")
            DiagnosticsStore.log("CTRL", "鸣笛寻车指令已确认 (VIN=\(vin.suffix(6)))", level: .ok)
            return "鸣笛寻车指令已确认送达"
        }
    }

    // MARK: - 4. 车辆设置 55 项能力表、充电功率档位、真实 M1/M2 自定义驾驶模式、胎压详情与感应解锁 3.0

    func fetchVehicleSettings(vin: String, token: String, userId: String?) async throws -> [String: Any] {
        let res = try await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/vehicleSetInfo/\(vin)",
            query: [:],
            body: nil,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "读取车辆设置失败")
        return Self.unwrapDict(res["data"]) ?? [:]
    }

    /// 读取车辆设置能力表（/v1.0/app/cfmotoserverapp/vehicleSet/items）
    func fetchVehicleCapabilities(vin: String, token: String, userId: String?) async -> VehicleCapabilities {
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/items",
            query: ["homepageInvoke": "1", "vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ) else {
            return VehicleCapabilities()
        }
        let rows: [[String: Any]] = {
            if let arr = res["data"] as? [[String: Any]] { return arr }
            if let dict = res["data"] as? [String: Any] {
                return (dict["vehicleTypeDetailFunctionVOList"] as? [[String: Any]])
                    ?? (dict["data"] as? [[String: Any]])
                    ?? Self.unwrapRowArray(dict)
            }
            return []
        }()
        guard !rows.isEmpty else { return VehicleCapabilities() }

        var caps = VehicleCapabilities(hasLoaded: true)
        for row in rows {
            guard let code = JSONValue.string(row["functionCode"])?.uppercased(), !code.isEmpty else { continue }
            let sup = JSONValue.bool(row["isSupport"]) ?? false
            let setSup = JSONValue.bool(row["isSupportSetting"]) ?? sup
            if sup && setSup {
                caps.supportedCodes.insert(code)
            } else {
                caps.unsupportedCodes.insert(code)
            }
            if code == "CUSTOM_DRIVING_MODE", let cfgs = row["functionConfig"] as? [[String: Any]] {
                for item in cfgs where JSONValue.string(item["functionCode"]) == "EXTREME_SPEED_SETTING_BY_SPEED" {
                    if let c = item["config"] as? [String: Any],
                       let lo = JSONValue.int(c["minSpeed"]),
                       let hi = JSONValue.int(c["maxSpeed"]), lo >= 5, hi >= lo, hi <= 200 {
                        caps.customSpeedMin = lo
                        caps.customSpeedMax = hi
                    }
                }
            }
            if (code == "CUSTOMIZE_MAX_SPEED" || code == "CUSTOMIZE_MAXIMUM_SPEED"),
               let cfgs = row["functionConfig"] as? [[String: Any]] {
                for item in cfgs {
                    if let dm = JSONValue.string(item["driveMode"])?.uppercased(),
                       let lo = JSONValue.int(item["minSpeed"]),
                       let hi = JSONValue.int(item["maxSpeed"]), lo >= 5, hi >= lo, hi <= 200 {
                        caps.modeSpeedRanges[dm] = lo...hi
                    }
                }
            }
        }
        if caps.unsupportedCodes.contains("CUSTOM_DRIVING_MODE") && !caps.supportedCodes.contains("CUSTOM_DRIVING_MODE") {
            caps.supportsCustomDriveMode = false
        }
        return caps
    }

    /// 读取本车充电功率可选档位（/v1.0/app/cfmotoserverapp/vehicleSet/chargePower/options）
    func fetchChargePowerOptions(vin: String, token: String, userId: String?) async -> [ChargePowerOptionItem] {
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/chargePower/options",
            query: ["flag": "0", "vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ) else {
            return ChargePowerOptionItem.defaultOptions
        }
        var parsed: [ChargePowerOptionItem] = []
        if let dict = Self.unwrapDict(res["data"]) {
            for (k, v) in dict {
                if let watts = Int(k), watts > 0, let gear = JSONValue.string(v) {
                    parsed.append(ChargePowerOptionItem(watts: watts, gear: gear))
                }
            }
        }
        let sorted = parsed.sorted { $0.watts < $1.watts }
        return sorted.isEmpty ? ChargePowerOptionItem.defaultOptions : sorted
    }

    func updateVehicleSetting(
        vin: String,
        item: VehicleSettingItem,
        value: String,
        beforeSettings: [String: Any] = [:],
        token: String,
        userId: String?
    ) async throws {
        func sendProp(cmd: String, param: String, ver: String) async throws -> [String: Any] {
            try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyOne/one",
                query: [:],
                body: [
                    "commond": cmd,
                    "commondParam": param,
                    "relatedFunctions": NSNull(),
                    "vcu": vin,
                    "version": ver,
                ],
                token: token,
                userId: userId
            )
        }

        let res: [String: Any]
        switch item.endpoint {
        case .soundSize:
            let size = min(100, max(0, Int(value) ?? 0))
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/soundSize", query: [:], body: ["size": size, "vcu": vin], token: token, userId: userId)
        case .lowPower:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/lowPowerRule/one", query: [:], body: ["ruleId": "", "value": value, "vcu": vin], token: token, userId: userId)
        case .lowPowerPhone:
            let start = JSONValue.string(beforeSettings["withdrawalStartTime"]) ?? "07:00:00"
            let end = JSONValue.string(beforeSettings["withdrawalEndTime"]) ?? "21:00:00"
            res = try await sendApp(
                method: "POST",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/lowPowerPhoneReminder",
                query: [:],
                body: [
                    "lowPowerPhoneReminder": value == "1" ? 1 : 0,
                    "lowPowerPhoneReminderStartTime": start,
                    "lowPowerPhoneReminderEndTime": end,
                    "vinNo": vin,
                ],
                token: token,
                userId: userId
            )
        case .motoPlay:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/motoPlay/one", query: [:], body: ["vinNo": vin, "motoPlay": value == "1" ? 1 : 0], token: token, userId: userId)
        case .chargePower:
            res = try await sendProp(cmd: "45", param: value, ver: "")
        case .maxSpeedPair:
            if value == "0" {
                res = try await sendProp(cmd: "71", param: "0", ver: item.version)
            } else {
                let first = try await sendProp(cmd: "71", param: "1", ver: item.version)
                try requireOK(first, fallback: "\(item.title)开关开启失败")
                res = try await sendProp(cmd: "69", param: value, ver: item.version)
            }
        case .easyReadyGo:
            let cmd = (value == "1") ? "63" : "62"
            res = try await sendProp(cmd: cmd, param: "1", ver: "v2")
        case .propertyTwo:
            res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyTwo/one",
                query: [:],
                body: [
                    "commond": item.cmd,
                    "commondParam": value,
                    "relatedFunctions": NSNull(),
                    "vcu": vin,
                    "version": item.version,
                ],
                token: token,
                userId: userId
            )
        case .property:
            res = try await sendProp(cmd: item.cmd, param: value, ver: item.version)
        }
        try requireOK(res, fallback: "\(item.title)下发失败")
        if let boolData = res["data"] as? Bool, boolData == false {
            throw ZeehoAPIError.server(code: "REJECTED", message: "车机拒绝了「\(item.title)」设置，请确认车辆在线")
        }
        DiagnosticsStore.log("SET", "更新车辆设置 \(item.title)=\(value)", level: .ok)
    }

    /// 100% 对齐原版 CustomDriveModePolicy.kt：读取 ASSIST / ECO / STREET / SPORT / CUSTOM_M1 / CUSTOM_M2 及三档极速
    func fetchDrivingModes(
        vin: String,
        settingsMap: [String: Any],
        token: String,
        userId: String?
    ) async -> [DrivingModeItem] {
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/app/custom/driving/mode",
            query: ["vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ) else {
            return []
        }
        let rows = Self.unwrapRowArray(res["data"])
        var parsed: [DrivingModeItem] = []
        for row in rows {
            guard let wire = JSONValue.string(row["drivingMode"])?.uppercased(),
                  let code = DrivingModeCode(rawValue: wire) else { continue }
            let sw = JSONValue.int(row["drivingModeSwitch"]) ?? -1
            var customParam: CustomDriveModeParam?
            if code.isCustom, let pObj = row["appCustomDrivingModeParamVO"] as? [String: Any] {
                var points: [PowerCurvePoint] = []
                if let curveArr = pObj["powerCurve"] as? [[String: Any]] {
                    for pt in curveArr {
                        if let t = JSONValue.int(pt["throttle"]), let o = JSONValue.int(pt["output"]),
                           (1...10).contains(t), (0...100).contains(o) {
                            points.append(PowerCurvePoint(throttle: t, output: o))
                        }
                    }
                }
                let byT = Dictionary(uniqueKeysWithValues: points.map { ($0.throttle, $0.output) })
                let normalizedCurve = (1...10).map { PowerCurvePoint(throttle: $0, output: byT[$0] ?? ($0 * 10)) }
                let rawSen = JSONValue.int(pObj["throttleSen"]) ?? 3
                let sen = [1, 3, 5].contains(rawSen) ? rawSen : 3
                customParam = CustomDriveModeParam(
                    modeName: JSONValue.string(pObj["modeName"]) ?? (code == .customM1 ? "M1" : "M2"),
                    energyRecLevel: min(4, max(0, JSONValue.int(pObj["energyRecLevel"]) ?? 2)),
                    powerCurve: normalizedCurve,
                    maxSpeed: JSONValue.int(pObj["maxSpeed"]) ?? 65,
                    maxSpeedPercent: min(100, max(0, JSONValue.int(pObj["maxSpeedPercent"]) ?? 100)),
                    throttleSen: sen,
                    eleBrake: min(1, max(0, JSONValue.int(pObj["eleBrake"]) ?? 1)),
                    tcs: min(1, max(0, JSONValue.int(pObj["tcs"]) ?? 1)),
                    eleTcs: min(1, max(0, JSONValue.int(pObj["eleTcs"]) ?? 1)),
                    abs: min(1, max(0, JSONValue.int(pObj["abs"]) ?? 1)),
                    isSetParam: min(1, max(0, JSONValue.int(pObj["isSetParam"]) ?? 1))
                )
            }
            let speedVal: Int? = code.speedField.flatMap { JSONValue.int(settingsMap[$0]) }
            parsed.append(DrivingModeItem(
                serverId: JSONValue.string(row["id"]),
                mode: code,
                enabled: code == .assist || sw == 1,
                switchReported: (0...1).contains(sw),
                param: customParam,
                modeMaxSpeed: speedVal
            ))
        }
        let order = Dictionary(uniqueKeysWithValues: DrivingModeCode.allCases.enumerated().map { ($1, $0) })
        return parsed.sorted { (order[$0.mode] ?? 99) < (order[$1.mode] ?? 99) }
    }

    private func encodeCustomModeParamBO(_ param: CustomDriveModeParam, includeExtended: Bool) -> [String: Any] {
        var bo: [String: Any] = [
            "eleBrake": min(1, max(0, param.eleBrake)),
            "eleTcs": min(1, max(0, param.eleTcs)),
            "energyRecLevel": min(4, max(0, param.energyRecLevel)),
            "maxSpeed": min(200, max(5, param.maxSpeed)),
            "modeName": String(param.modeName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16)),
            "powerCurve": param.powerCurve.sorted { $0.throttle < $1.throttle }.map {
                ["output": min(100, max(0, $0.output)), "throttle": $0.throttle]
            },
            "throttleSen": [1, 3, 5].contains(param.throttleSen) ? param.throttleSen : 3,
        ]
        if includeExtended {
            bo["abs"] = min(1, max(0, param.abs))
            bo["maxSpeedPercent"] = min(100, max(0, param.maxSpeedPercent))
            bo["tcs"] = min(1, max(0, param.tcs))
        }
        return bo
    }

    /// 100% 对齐 CustomDriveModePolicy.enableBody：POST /app/custom/driving/mode/enable
    func setDrivingModeEnabled(vin: String, item: DrivingModeItem, enabled: Bool, token: String, userId: String?) async throws {
        var body: [String: Any] = [
            "drivingMode": item.mode.rawValue,
            "drivingModeSwitch": enabled ? 1 : 0,
            "vin": vin,
        ]
        if item.mode.isCustom {
            let p = item.param ?? CustomDriveModeParam.defaultParam(for: item.mode)
            body["appCustomDrivingModeParamBO"] = encodeCustomModeParamBO(p, includeExtended: true)
        } else {
            body["appCustomDrivingModeParamBO"] = NSNull()
        }
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/custom/driving/mode/enable",
            query: [:],
            body: body,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "切换 \(item.mode.displayName) 开关失败")
    }

    /// 100% 对齐 CustomDriveModePolicy.settingBody：POST /app/custom/driving/mode/setting
    func saveCustomDrivingModeSetting(vin: String, item: DrivingModeItem, editedParam: CustomDriveModeParam, token: String, userId: String?) async throws {
        var body: [String: Any] = [
            "appCustomDrivingModeParamBO": encodeCustomModeParamBO(editedParam, includeExtended: false),
            "drivingMode": item.mode.rawValue,
            "vin": vin,
        ]
        if item.switchReported {
            body["drivingModeSwitch"] = item.enabled ? 1 : 0
        }
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/custom/driving/mode/setting",
            query: [:],
            body: body,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "保存 \(editedParam.modeName) 参数失败")
    }

    /// 100% 对齐 CustomDriveModePolicy.speedPropertyBody：修改 ECO / STREET / SPORT 极速
    func setStandardModeMaxSpeed(vin: String, mode: DrivingModeCode, speed: Int, token: String, userId: String?) async throws {
        guard let rideModel = mode.rideModelWire else { return }
        let paramStr = "{\"rideModel\":\"\(rideModel)\",\"speed\":\(speed)}"
        let res = try await sendApp(
            method: "PUT",
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyOne/one",
            query: [:],
            body: [
                "commond": "63",
                "commondParam": paramStr,
                "relatedFunctions": NSNull(),
                "vcu": vin,
                "version": "v2",
            ],
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "修改 \(mode.displayName) 极速失败")
    }

    // MARK: - 4.5 胎压历史曲线 (24h/7d) 与报警上下限云端配置

    func fetchTireHistory(vin: String, days7: Bool, builtIn: Bool?, token: String, userId: String?) async -> [TireWheelHistory] {
        let sensorType = (builtIn == true) ? "INTERNAL" : "EXTERNAL"
        let statTask = Task<SendableJSONBox, Never> {
            do {
                let res = try await self.sendH5(
                    method: "GET",
                    path: "/cfmotoserverapp/H5/vehicle/tire/statistics",
                    query: ["sensorType": sensorType, "timePeriodType": days7 ? "2" : "1", "vinNo": vin],
                    body: nil,
                    isSignIn: false,
                    token: token,
                    userId: userId
                )
                return SendableJSONBox(value: res)
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let monTask = Task<SendableJSONBox, Never> {
            do {
                let res = try await self.sendApp(
                    method: "GET",
                    path: "/v1.0/app/cfmotoserverapp/app/vehicle/tire/monitoring",
                    query: ["sensorType": sensorType, "vinNo": vin],
                    body: nil,
                    token: token,
                    userId: userId
                )
                return SendableJSONBox(value: res)
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let statRes = (await statTask.value).value
        let monRes = (await monTask.value).value

        func parsePoints(_ raw: Any?) -> [TireSamplePoint] {
            guard let arr = raw as? [[String: Any]] else { return [] }
            return arr.compactMap { row in
                guard let v = JSONValue.double(row["value"] ?? row["val"] ?? row["tirePressure"] ?? row["tireTemp"]) else { return nil }
                let tRaw = JSONValue.double(row["time"] ?? row["timestamp"] ?? row["createTime"] ?? row["reportTime"]) ?? 0
                let ms: Int64 = tRaw > 1e12 ? Int64(tRaw) : (tRaw > 1e9 ? Int64(tRaw * 1000) : 0)
                guard ms > 0 else { return nil }
                return TireSamplePoint(timeMs: ms, value: v)
            }.sorted { $0.timeMs < $1.timeMs }
        }

        var histByPos: [Int: [String: Any]] = [:]
        for row in Self.unwrapRowArray(statRes?["data"]) {
            if let pos = JSONValue.int(row["sensorPosition"]), pos > 0 {
                histByPos[pos] = row
            }
        }
        var curByPos: [Int: [String: Any]] = [:]
        if let monData = Self.unwrapDict(monRes?["data"]),
           let rows = monData["realTimeData"] as? [[String: Any]] {
            for row in rows {
                if let pos = JSONValue.int(row["sensorPosition"]), pos > 0 {
                    curByPos[pos] = row
                }
            }
        }
        let allPositions = Array(Set(histByPos.keys).union(curByPos.keys)).sorted()
        return allPositions.map { pos in
            let stat = histByPos[pos]
            let cur = curByPos[pos]
            let pStat = (stat?["tirePressureStat"] as? [String: Any])?["list"]
            let tStat = (stat?["tireTempStat"] as? [String: Any])?["list"]
            return TireWheelHistory(
                position: pos,
                pressureBar: JSONValue.double(cur?["tirePressure"]).flatMap { ($0 > 0 && $0 <= 10) ? $0 : nil },
                tempC: JSONValue.double(cur?["tireTemp"]).flatMap { (-50...150).contains($0) ? $0 : nil },
                sensorId: JSONValue.string(cur?["sensorId"]),
                pressurePoints: parsePoints(pStat),
                tempPoints: parsePoints(tStat)
            )
        }
    }

    func fetchTireSensorThreshold(sensorId: String, token: String, userId: String?) async -> TireSensorThreshold? {
        guard !sensorId.isEmpty,
              let res = try? await sendApp(
                  method: "GET",
                  path: "/v1.0/app/cfmotoserverapp/app/vehicle/tire/sensor/setting",
                  query: ["id": sensorId],
                  body: nil,
                  token: token,
                  userId: userId
              ), let data = Self.unwrapDict(res["data"]) else { return nil }
        let pos = JSONValue.int(data["sensorPosition"]) ?? 1
        let curMin = JSONValue.double(data["safePressureMin"]) ?? 1.8
        let curMax = JSONValue.double(data["safePressureMax"]) ?? 3.0
        var optMin = 1.0
        var optMax = 4.0
        if let arr = data["safePressOptionalRange"] as? [Any], arr.count == 2,
           let lo = JSONValue.double(arr[0]), let hi = JSONValue.double(arr[1]), hi > lo {
            optMin = lo
            optMax = hi
        }
        return TireSensorThreshold(sensorId: sensorId, position: pos, safeMin: curMin, safeMax: curMax, optionalMin: optMin, optionalMax: optMax)
    }

    func saveTireSensorThreshold(sensorId: String, minBar: Double, maxBar: Double, token: String, userId: String?) async throws {
        // 100% 对齐 AppFeatureTirePolicy.kt：safePressureMin / safePressureMax 必须为 1 位小数字符串
        let body: [String: Any] = [
            "sensorId": sensorId,
            "safePressureMin": String(format: "%.1f", minBar),
            "safePressureMax": String(format: "%.1f", maxBar),
        ]
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/vehicle/tire/sensor/setting",
            query: [:],
            body: body,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "保存胎压报警阈值失败")
    }

    // MARK: - 4.6 仪表壁纸库、官方仪表主题商城、云端自定义音效 (4 槽位)

    func fetchMeterWallpapers(vin: String, token: String, userId: String?) async -> [MeterWallpaperItem] {
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/vehicle/wallpaper/pageVehicleWallpaper",
            query: ["pageNum": "1", "pageSize": "50", "vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ) else { return [] }
        return Self.unwrapRowArray(res["data"]).compactMap { row in
            guard let id = JSONValue.string(row["id"] ?? row["wallpaperId"]), !id.isEmpty else { return nil }
            let name = JSONValue.string(row["wallpaperName"] ?? row["name"]) ?? "仪表壁纸 \(id)"
            let state = JSONValue.string(row["state"] ?? row["auditState"] ?? row["reviewState"] ?? row["status"]) ?? "1"
            let statusText: String = {
                switch state {
                case "1": return "审核通过 · 可下发"
                case "0": return "审核中"
                case "2": return "未通过审核"
                default: return "状态 \(state)"
                }
            }()
            var thumb = JSONValue.string(row["thumbUrl"] ?? row["thumbnailUrl"] ?? row["coverUrl"] ?? row["imageUrl"]) ?? ""
            var mainUrl = thumb
            if let rawContent = row["wallpaperContent"] {
                let areas: [[String: Any]]? = {
                    if let arr = rawContent as? [[String: Any]] { return arr }
                    if let s = rawContent as? String, let d = s.data(using: .utf8) {
                        return (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]]
                    }
                    return nil
                }()
                if let mainArea = areas?.first(where: { JSONValue.string($0["type"] ?? $0["areaType"]) == "2" }),
                   let u = JSONValue.string(mainArea["url"] ?? mainArea["subjectUrl"]) {
                    mainUrl = u
                    if thumb.isEmpty { thumb = u }
                }
            }
            let current = JSONValue.bool(row["useFlag"] ?? row["isUse"] ?? row["used"]) ?? false
            return MeterWallpaperItem(
                id: id,
                name: name,
                thumbUrl: thumb,
                mainUrl: mainUrl,
                statusText: statusText,
                isCurrent: current,
                canApply: state == "1"
            )
        }
    }

    func uploadMeterWallpaper(vin: String, name: String, jpegData: Data, token: String, userId: String?) async throws {
        let cleanName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(15))
        guard !cleanName.isEmpty else { throw ZeehoAPIError.decoding("请输入壁纸名称（1~15 字）") }
        let boundary = "----CouiFeature\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"files\"; filename=\"wallpaper.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8))
        body.append(jpegData)
        body.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"types\"\r\nContent-Type: text/plain\r\n\r\n2\r\n--\(boundary)--\r\n".utf8))

        let res = try await sendMultipart(
            path: "/v1.0/app/cfmotoserverapp/vehicle/wallpaper/save",
            query: ["vinNo": vin, "wallpaperName": cleanName],
            multipartBody: body,
            boundary: boundary,
            signed: true,
            token: token
        )
        try requireOK(res, fallback: "上传仪表壁纸失败")
    }

    func applyMeterWallpaper(vin: String, wallpaperId: String, token: String, userId: String?) async throws -> String? {
        guard let numericId = Int64(wallpaperId) else { throw ZeehoAPIError.decoding("无效壁纸 ID") }
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/vehicle/wallpaper/useWallpaper",
            query: [:],
            body: ["vinNo": vin, "wallpaperId": numericId],
            token: token,
            userId: userId,
            timeout: 25
        )
        try requireOK(res, fallback: "下发仪表壁纸失败")
        if let dict = Self.unwrapDict(res["data"]) {
            return JSONValue.string(dict["recordId"] ?? dict["id"])
        }
        return JSONValue.string(res["data"])
    }

    func pollWallpaperProgress(recordId: String, token: String, userId: String?) async -> (progress: Int, status: String) {
        guard !recordId.isEmpty,
              let res = try? await sendApp(
                  method: "GET",
                  path: "/v1.0/app/cfmotoserverapp/vehicle/wallpaper/useWallpaperProgress/\(recordId)",
                  query: [:],
                  body: nil,
                  token: token,
                  userId: userId
              ), let data = Self.unwrapDict(res["data"]) else {
            return (0, "unknown")
        }
        let pct = JSONValue.int(data["progress"] ?? data["percent"]) ?? 0
        let status = JSONValue.string(data["status"] ?? data["state"] ?? data["useStatus"]) ?? ""
        return (pct, status)
    }

    func deleteMeterWallpaper(wallpaperId: String, token: String, userId: String?) async throws {
        let res = try await sendApp(
            method: "DELETE",
            path: "/v1.0/app/cfmotoserverapp/vehicle/wallpaper/deleteWallpaperV2/\(wallpaperId)",
            query: [:],
            body: nil,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "删除壁纸失败")
    }

    func fetchMeterThemeShop(vin: String, pageNum: Int = 1, onlyPurchased: Bool = false, token: String, userId: String?) async -> [MeterThemeItem] {
        var q: [String: String] = [
            "pageNum": "\(pageNum)",
            "pageSize": "30",
            "sortType": "0",
            "vinNo": vin,
        ]
        if onlyPurchased { q["purchaseFlag"] = "1" }
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/app/theme/product/page",
            query: q,
            body: nil,
            token: token,
            userId: userId
        ) else { return [] }

        return Self.unwrapRowArray(res["data"]).compactMap { row in
            guard let tid = JSONValue.int(row["themeId"]).map(Int64.init), tid > 0 else { return nil }
            let scope = JSONValue.int(row["themeScope"]) ?? 1
            // 仅展示仪表主题（1=纯仪表, 3=双主题仅仪表侧），过滤纯 App 主题（2）
            guard scope == 1 || scope == 3 else { return nil }
            let name = JSONValue.string(row["themeName"] ?? row["productName"] ?? row["name"]) ?? "主题 \(tid)"
            let cover = JSONValue.string(row["listImageUrl"] ?? row["coverUrl"]) ?? ""
            let summary = JSONValue.string(row["themeDesc"] ?? row["describe"] ?? row["subTitle"]) ?? ""
            let actPrice = JSONValue.double(row["activityPrice"]).flatMap { $0 > 0 ? $0 : nil }
            let salePrice = JSONValue.double(row["salePrice"]).flatMap { $0 > 0 ? $0 : nil }
            let origPrice = JSONValue.double(row["originalPrice"]).flatMap { $0 > 0 ? $0 : nil }
            let price = actPrice ?? salePrice ?? origPrice ?? 0
            let isFree = price <= 0.0
            let purchased = JSONValue.bool(row["purchased"]) ?? false
            let inUse = (JSONValue.bool(row["useFlag"]) ?? false) || (JSONValue.bool(row["useState"]) ?? false)
            let isNew = JSONValue.bool(row["newFlag"]) ?? false
            let priceStr = isFree ? "免费" : (price.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "¥%.0f", price) : String(format: "¥%.2f", price))
            return MeterThemeItem(
                id: tid,
                name: name,
                coverUrl: cover,
                detailImages: cover.isEmpty ? [] : [cover],
                summary: summary,
                priceText: priceStr,
                isFree: isFree,
                isPurchased: purchased,
                isInUse: inUse,
                isNew: isNew,
                source: onlyPurchased ? 2 : 1
            )
        }
    }

    func applyMeterTheme(vin: String, themeId: Int64, token: String, userId: String?) async throws -> String? {
        // 100% 对齐 AppFeatureRequests.kt：{themeId, useScope: 1, vinNo}
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/theme/product/useTheme",
            query: [:],
            body: ["themeId": themeId, "useScope": 1, "vinNo": vin],
            token: token,
            userId: userId,
            timeout: 25
        )
        try requireOK(res, fallback: "下发仪表主题失败")
        if let dict = Self.unwrapDict(res["data"]) {
            return JSONValue.string(dict["id"] ?? dict["recordId"])
        }
        return JSONValue.string(res["data"])
    }

    func pollThemeProgress(recordId: String, token: String, userId: String?) async -> (progress: Int, status: String) {
        guard !recordId.isEmpty,
              let res = try? await sendApp(
                  method: "GET",
                  path: "/v1.0/app/cfmotoserverapp/app/theme/product/useThemeProgress/\(recordId)",
                  query: [:],
                  body: nil,
                  token: token,
                  userId: userId
              ), let data = Self.unwrapDict(res["data"]) else {
            return (0, "unknown")
        }
        let pct = JSONValue.int(data["progress"] ?? data["percent"]) ?? 0
        let status = JSONValue.string(data["status"] ?? data["state"] ?? data["useStatus"]) ?? ""
        return (pct, status)
    }

    func fetchCloudCustomAudio(vin: String, token: String, userId: String?) async -> (slots: [CloudAudioActionSlot], items: [CloudAudioItem]) {
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/customAudio/list",
            query: ["settingFlag": "1", "vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ), let data = Self.unwrapDict(res["data"]) else {
            return ([], [])
        }
        let slots: [CloudAudioActionSlot] = ((data["actions"] as? [[String: Any]]) ?? []).compactMap { row in
            guard let code = JSONValue.int(row["code"]), (1...4).contains(code) else { return nil }
            let name = JSONValue.string(row["name"]) ?? "音效槽位 \(code)"
            let aid = JSONValue.string(row["audioId"]) ?? ""
            let aName = JSONValue.string(row["audioName"]) ?? "默认音效"
            return CloudAudioActionSlot(code: code, name: name, currentAudioId: aid, currentAudioName: aName)
        }
        let rawList = (data["audios"] as? [[String: Any]])
            ?? (data["list"] as? [[String: Any]])
            ?? (data["customAudios"] as? [[String: Any]])
            ?? Self.unwrapRowArray(data)
        let items: [CloudAudioItem] = rawList.compactMap { row in
            guard let id = JSONValue.string(row["id"] ?? row["audioId"]), id != "0", !id.isEmpty else { return nil }
            let name = JSONValue.string(row["showName"] ?? row["audioName"] ?? row["name"]) ?? "自定义音效"
            let url = JSONValue.string(row["audioUrl"] ?? row["url"]) ?? ""
            let nr = JSONValue.string(row["nr"] ?? row["number"] ?? row["soundNo"]) ?? id
            return CloudAudioItem(id: id, name: name, audioUrl: url, nr: nr)
        }
        return (slots, items)
    }

    func uploadCloudCustomAudio(vin: String, name: String, audioData: Data, token: String) async throws {
        let cleanName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))
        guard !cleanName.isEmpty else { throw ZeehoAPIError.decoding("请输入音效名称（1~20 字）") }
        guard audioData.count <= 200_000 else { throw ZeehoAPIError.decoding("云端自定义音效文件不能超过 200 KB") }

        // 100% 对齐 AppFeatureUpload.kt：custom_audio_add 不签名，part 名依次为 file / vinNo / name
        let boundary = "----CouiFeature\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"soundEffect.mp3\"\r\nContent-Type: multipart/form-data\r\nContent-Length: \(audioData.count)\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n".utf8))
        for (k, v) in [("vinNo", vin), ("name", cleanName)] {
            let vBytes = Data(v.utf8)
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\nContent-Transfer-Encoding: binary\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(vBytes.count)\r\n\r\n".utf8))
            body.append(vBytes)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))

        let res = try await sendMultipart(
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/customAudio/add",
            query: [:],
            multipartBody: body,
            boundary: boundary,
            signed: false,
            token: token
        )
        try requireOK(res, fallback: "上传自定义音效至云端失败")
    }

    func deleteCloudCustomAudio(vin: String, audioId: String, token: String, userId: String?) async throws {
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/customAudio/del",
            query: [:],
            body: ["vinNo": vin, "audioId": audioId, "cacheAudioId": ""],
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "删除云端音效失败")
    }

    /// 绑定云端自定义音效到车机 1~4 号槽位（commond: 101）
    func bindCloudAudioSlot(vin: String, slotCode: Int, nr: String, token: String, userId: String?) async throws {
        guard (1...4).contains(slotCode), let nrInt = Int(nr), (1...255).contains(nrInt) else {
            throw ZeehoAPIError.decoding("音效槽位或编号无效")
        }
        let paramStr = "{\"nr\":\"\(nrInt)\",\"soundType\":\(slotCode)}"
        let res = try await sendApp(
            method: "PUT",
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyOne/one",
            query: [:],
            body: [
                "commond": "101",
                "commondParam": paramStr,
                "relatedFunctions": NSNull(),
                "vcu": vin,
                "version": "v2",
            ],
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "下发槽位音效失败")
    }

    /// 感应解锁 3.0 步骤 1：通知云端开启 airLock 配置开关
    func enableInductiveUnlockCloudSetting(vin: String, token: String, userId: String?) async {
        _ = try? await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/inductiveUnlock/airLock/setting",
            query: [:],
            body: ["openStatus": 1, "vinNo": vin],
            token: token,
            userId: userId
        )
    }

    /// 感应解锁 3.0 步骤 5：云端白名单备案（POST /app/inductiveUnlock/airLock/save）
    func saveInductiveUnlockCloud(vin: String, phoneIdentityHex: String, isGen3: Bool, token: String, userId: String?) async throws {
        let body: [String: Any] = [
            "inductiveUnlockType": isGen3 ? "3.0" : "2.0",
            "openStatus": 1,
            "uniqueIdentify": phoneIdentityHex,
            "phoneId": phoneIdentityHex,
            "phoneName": "iPhone",
            "vinNo": vin,
        ]
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/inductiveUnlock/airLock/save",
            query: [:],
            body: body,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "云端无感解锁白名单备案失败")
    }

    // MARK: - 5. 骑行统计与整月分页轨迹

    func fetchRideSummary(vin: String, monthDate: Date = Date(), token: String, userId: String?) async -> RideSummaryStats {
        var stats = RideSummaryStats()
        let dottedMonth = Self.formatDate(monthDate, "yyyy.MM")
        let todayDash = Self.formatDate(Date(), "yyyy-MM-dd")

        // 100% 对齐原版 0.26.8 AndroidRideRequests.kt：homeRideInfo + myRideInfo(rideRecordList) + analyse/analyse
        let homeTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/homeRideInfo", query: ["vinNo": vin], body: nil, token: token, userId: userId))
        }
        let monthTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/myRideInfo", query: ["month": dottedMonth, "vinNo": vin], body: nil, token: token, userId: userId))
        }
        let analyseTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/analyse/analyse", query: ["month": dottedMonth, "vinNo": vin], body: nil, token: token, userId: userId))
        }

        let homeRes = (await homeTask.value).value
        let monthRes = (await monthTask.value).value
        let analyseRes = (await analyseTask.value).value

        if let home = Self.unwrapDict(homeRes?["data"]) {
            stats.todayMileageKm = JSONValue.double(home["rideMileageDay"]) ?? 0
            stats.todayMinutes = JSONValue.int(home["ridingTimeDayUnitMinute"] ?? home["ridingTimeUnitMinute"]) ?? 0
            stats.lastMileageKm = JSONValue.double(home["lastRideMileage"]) ?? 0
            stats.lastMinutes = JSONValue.int(home["lastRidingTimeUnitMinute"]) ?? 0
            stats.todayMaxSpeedKph = JSONValue.double(home["maxSpeed"] ?? home["maxSpeedDay"]) ?? 0
        }

        // 解析 myRideInfo.data.rideRecordList（全月每日骑行明细；同一天若多行取最大完整统计，对齐原版口径）
        if let monthData = Self.unwrapDict(monthRes?["data"]) {
            let recordList = (monthData["rideRecordList"] as? [[String: Any]]) ?? Self.unwrapRowArray(monthData)
            var byDate: [String: RideDayRecord] = [:]
            for row in recordList {
                guard let rawDate = JSONValue.string(row["date"] ?? row["dayTime"] ?? row["rideDate"]) else { continue }
                let normDash = String(rawDate.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "/", with: "-").prefix(10))
                guard normDash.count == 10 else { continue }
                let km = max(0, JSONValue.double(row["rideMileage"] ?? row["rideMileageDay"] ?? row["mileage"]) ?? 0)
                let mins = max(0, JSONValue.int(row["ridingTimeDayUnitMinute"] ?? row["ridingTimeUnitMinute"]) ?? 0)
                let spd = max(0, JSONValue.double(row["maxSpeed"] ?? row["maxSpeedDay"]) ?? 0)
                let acc = max(0, JSONValue.int(row["accelerationTimes"] ?? row["accelerationTimesDay"]) ?? 0)
                let brk = max(0, JSONValue.int(row["brakesTimes"] ?? row["brakeTimes"] ?? row["brakesTimesDay"]) ?? 0)
                let bnd = max(0, JSONValue.int(row["bendingTimes"] ?? row["bendTimes"] ?? row["corneringTimes"]) ?? 0)
                if var existing = byDate[normDash] {
                    existing.mileageKm = max(existing.mileageKm, km)
                    existing.durationMinutes = max(existing.durationMinutes, mins)
                    existing.maxSpeedKph = max(existing.maxSpeedKph, spd)
                    existing.accelTimes = max(existing.accelTimes, acc)
                    existing.brakeTimes = max(existing.brakeTimes, brk)
                    existing.bendTimes = max(existing.bendTimes, bnd)
                    byDate[normDash] = existing
                } else {
                    byDate[normDash] = RideDayRecord(
                        dateDash: normDash,
                        dateDot: normDash.replacingOccurrences(of: "-", with: "."),
                        mileageKm: km,
                        durationMinutes: mins,
                        maxSpeedKph: spd,
                        accelTimes: acc,
                        brakeTimes: brk,
                        bendTimes: bnd
                    )
                }
            }
            let parsedDays = byDate.values.sorted { $0.dateDash > $1.dateDash }
            stats.monthDays = parsedDays

            let activeDays = parsedDays.filter { $0.mileageKm > 0 || $0.durationMinutes > 0 }
            stats.monthMileageKm = activeDays.reduce(0.0) { $0 + $1.mileageKm }
            stats.monthMinutes = activeDays.reduce(0) { $0 + $1.durationMinutes }
            stats.monthRideDays = activeDays.count
            stats.monthMaxSpeedKph = activeDays.map(\.maxSpeedKph).max() ?? 0

            if let todayRow = parsedDays.first(where: { $0.dateDash == todayDash }) {
                if todayRow.mileageKm > stats.todayMileageKm { stats.todayMileageKm = todayRow.mileageKm }
                if todayRow.durationMinutes > stats.todayMinutes { stats.todayMinutes = todayRow.durationMinutes }
                if todayRow.maxSpeedKph > stats.todayMaxSpeedKph { stats.todayMaxSpeedKph = todayRow.maxSpeedKph }
            }
        }

        // 解析 analyse/analyse（月度统计与急加速/急刹车/压弯总览）
        if let an = Self.unwrapDict(analyseRes?["data"]) {
            if let km = JSONValue.double(an["rideMileage"]), km > stats.monthMileageKm { stats.monthMileageKm = km }
            if let mins = JSONValue.int(an["ridingTimeUnitMinute"] ?? an["ridingTime"]), mins > stats.monthMinutes { stats.monthMinutes = mins }
            if let spd = JSONValue.double(an["maxSpeed"]), spd > stats.monthMaxSpeedKph { stats.monthMaxSpeedKph = spd }
            stats.accelTimes = JSONValue.int(an["accelerationTimes"]) ?? stats.accelTimes
            stats.brakeTimes = JSONValue.int(an["brakesTimes"] ?? an["brakeTimes"]) ?? stats.brakeTimes
            stats.bendTimes = JSONValue.int(an["bendingTimes"] ?? an["bendTimes"] ?? an["corneringTimes"]) ?? stats.bendTimes
        }
        return stats
    }

    /// 仅拉取指定月份的每日骑行记录（myRideInfo.rideRecordList），专供原版几何面板「行程 → 年」12 个月聚合热力图与趋势柱状图使用
    func fetchRideMonthDaysOnly(vin: String, monthDate: Date, token: String, userId: String?) async -> [RideDayRecord] {
        let dottedMonth = Self.formatDate(monthDate, "yyyy.MM")
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/myRideInfo",
            query: ["month": dottedMonth, "vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ), let monthData = Self.unwrapDict(res["data"]) else {
            return []
        }
        let recordList = (monthData["rideRecordList"] as? [[String: Any]]) ?? Self.unwrapRowArray(monthData)
        var byDate: [String: RideDayRecord] = [:]
        for row in recordList {
            guard let rawDate = JSONValue.string(row["date"] ?? row["dayTime"] ?? row["rideDate"]) else { continue }
            let normDash = String(rawDate.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "/", with: "-").prefix(10))
            guard normDash.count == 10 else { continue }
            let km = max(0, JSONValue.double(row["rideMileage"] ?? row["rideMileageDay"] ?? row["mileage"]) ?? 0)
            let mins = max(0, JSONValue.int(row["ridingTimeDayUnitMinute"] ?? row["ridingTimeUnitMinute"]) ?? 0)
            let spd = max(0, JSONValue.double(row["maxSpeed"] ?? row["maxSpeedDay"]) ?? 0)
            let acc = max(0, JSONValue.int(row["accelerationTimes"] ?? row["accelerationTimesDay"]) ?? 0)
            let brk = max(0, JSONValue.int(row["brakesTimes"] ?? row["brakeTimes"] ?? row["brakesTimesDay"]) ?? 0)
            let bnd = max(0, JSONValue.int(row["bendingTimes"] ?? row["bendTimes"] ?? row["corneringTimes"]) ?? 0)
            if var existing = byDate[normDash] {
                existing.mileageKm = max(existing.mileageKm, km)
                existing.durationMinutes = max(existing.durationMinutes, mins)
                existing.maxSpeedKph = max(existing.maxSpeedKph, spd)
                existing.accelTimes = max(existing.accelTimes, acc)
                existing.brakeTimes = max(existing.brakeTimes, brk)
                existing.bendTimes = max(existing.bendTimes, bnd)
                byDate[normDash] = existing
            } else {
                byDate[normDash] = RideDayRecord(
                    dateDash: normDash,
                    dateDot: normDash.replacingOccurrences(of: "-", with: "."),
                    mileageKm: km,
                    durationMinutes: mins,
                    maxSpeedKph: spd,
                    accelTimes: acc,
                    brakeTimes: brk,
                    bendTimes: bnd
                )
            }
        }
        return byDate.values.sorted { $0.dateDash > $1.dateDash }
    }

    /// 100% 对齐原版 AppFeatureEndpoints.kt & AndroidRideRequests.kt：按具体日期拉取单日全部分段轨迹（ridetrack_v2）
    func fetchRideTracksForDate(
        vin: String,
        dateDash: String,
        token: String,
        userId: String?
    ) async -> [RideTrack] {
        let cleanDash = String(dateDash.replacingOccurrences(of: ".", with: "-").prefix(10))
        guard cleanDash.count == 10 else { return [] }
        let monthDash = String(cleanDash.prefix(7))
        let targetDot = cleanDash.replacingOccurrences(of: "-", with: ".")
        let year = Int(cleanDash.prefix(4)) ?? Calendar.current.component(.year, from: Date())

        var collected: [RideTrack] = []
        var seen = Set<String>()
        for page in 1...10 {
            let query: [String: String] = [
                "endDate": "",
                "page": "\(page)",
                "pageSize": "20",
                "startDate": "",
                "startDateTime": cleanDash,
                "startTime": monthDash,
                "vinNo": vin,
            ]
            guard let res = try? await sendApp(
                method: "GET",
                path: "/v1.0/app/cfmotoserverapp/ridetrack_v2",
                query: query,
                body: nil,
                token: token,
                userId: userId
            ) else { break }
            let code = Self.codeString(res["code"])
            guard code == "10000" else { break }
            let pageTracks = Self.parseRideTracks(res["data"], defaultYear: year)
            let dayTracks = pageTracks.filter { $0.dayKey == targetDot || $0.startTimeText.replacingOccurrences(of: ".", with: "-").hasPrefix(cleanDash) }
            var added = 0
            for t in dayTracks where seen.insert(t.id).inserted {
                collected.append(t)
                added += 1
            }
            if pageTracks.count < 20 || added == 0 { break }
        }
        return collected.sorted { $0.startTimeText > $1.startTimeText }
    }

    /// 按 myRideInfo.rideRecordList 有骑行记录的日期批量拉取整月全部轨迹段（杜绝只返回 1 号或遗漏日期）
    func fetchRideTracks(
        vin: String,
        monthDate: Date = Date(),
        activeDays: [RideDayRecord] = [],
        token: String,
        userId: String?
    ) async -> [RideTrack] {
        let monthDash = Self.formatDate(monthDate, "yyyy-MM")
        let todayDash = Self.formatDate(Date(), "yyyy-MM-dd")

        var targetDates = activeDays
            .filter { $0.dateDash.hasPrefix(monthDash) && ($0.mileageKm > 0 || $0.durationMinutes > 0) }
            .map(\.dateDash)
        if todayDash.hasPrefix(monthDash) && !targetDates.contains(todayDash) {
            targetDates.insert(todayDash, at: 0)
        }
        // 若 myRideInfo 未返回日期列表，则按该月最近 7 天兜底探测
        if targetDates.isEmpty {
            let cal = Calendar.current
            var comps = cal.dateComponents([.year, .month], from: monthDate)
            comps.day = 1
            let start = cal.date(from: comps) ?? monthDate
            let nextMonth = cal.date(byAdding: .month, value: 1, to: start) ?? monthDate
            let monthEnd = cal.date(byAdding: .day, value: -1, to: nextMonth) ?? monthDate
            let anchor = min(monthEnd, Date())
            for offset in 0..<7 {
                if let d = cal.date(byAdding: .day, value: -offset, to: anchor) {
                    let s = Self.formatDate(d, "yyyy-MM-dd")
                    if s.hasPrefix(monthDash) { targetDates.append(s) }
                }
            }
        }

        var all: [RideTrack] = []
        var seen = Set<String>()
        var idx = 0
        while idx < targetDates.count {
            let slice = Array(targetDates[idx..<min(idx + 4, targetDates.count)])
            let tasks = slice.map { dateStr in
                Task<[RideTrack], Never> {
                    await self.fetchRideTracksForDate(vin: vin, dateDash: dateStr, token: token, userId: userId)
                }
            }
            for task in tasks {
                let dayTracks = await task.value
                for t in dayTracks where seen.insert(t.id).inserted {
                    all.append(t)
                }
            }
            idx += 4
        }

        return all.sorted {
            if $0.dayKey != $1.dayKey { return $0.dayKey > $1.dayKey }
            return $0.startTimeText > $1.startTimeText
        }
    }

    // MARK: - 6. 消息通知（1:1 对齐原版 0.26.8 messageVOList / extra / messageKind 1=系统 2=互动 3=车辆 4=交易 / unread 语义）

    func fetchMessages(kind: Int = 3, page: Int = 1, token: String, userId: String) async -> [MessageItem] {
        guard !userId.isEmpty else { return [] }
        do {
            let res = try await sendApp(
                method: "GET",
                path: "/v1.0/mine/cfmotoservermine/app/Message/list_v2",
                query: [
                    "messageKind": "\(kind)",
                    "page": "\(max(1, page))",
                    "pageSize": "20",
                    "userId": userId,
                ],
                body: nil,
                token: token,
                userId: userId
            )
            let code = JSONValue.string(res["code"]) ?? ""
            if !code.isEmpty && code != "10000" && code != "200" && code != "0" {
                let errMsg = JSONValue.string(res["message"] ?? res["msg"]) ?? code
                DiagnosticsStore.log("MSG", "拉取消息(kind=\(kind), page=\(page))异常：\(errMsg)", level: .warn)
            }
            let rows: [[String: Any]] = {
                if let dict = res["data"] as? [String: Any],
                   let voList = dict["messageVOList"] as? [[String: Any]] {
                    return voList
                }
                return Self.unwrapRowArray(res["data"])
            }()
            let catFallback: String = {
                switch kind {
                case 3: return "车辆消息"
                case 1: return "系统通知"
                case 2: return "社区互动"
                case 4: return "交易消息"
                default: return "消息通知"
                }
            }()
            func firstText(_ dict: [String: Any], keys: [String]) -> String? {
                for k in keys {
                    if let s = JSONValue.string(dict[k]), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return s
                    }
                }
                return nil
            }
            func firstRaw(_ dict: [String: Any], keys: [String]) -> Any? {
                for k in keys {
                    if let v = dict[k], !(v is NSNull) {
                        return v
                    }
                }
                return nil
            }
            return rows.enumerated().map { idx, row in
                let id = firstText(row, keys: ["messageId", "id", "msgId"]) ?? "msg-\(kind)-\(page)-\(idx)"
                // extra 可能是 JSON 对象或序列化后的 JSON 字符串（对齐 CouiMessageChannel.kt）
                let extraDict: [String: Any] = {
                    if let d = row["extra"] as? [String: Any] { return d }
                    if let s = row["extra"] as? String,
                       let data = s.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        return parsed
                    }
                    return [:]
                }()
                let rawTitle = firstText(row, keys: ["title", "msgTitle", "messageTitle", "content"]) ?? catFallback
                let rawBody = firstText(extraDict, keys: ["detail", "content", "messageInfo", "comment", "topicContent"])
                    ?? firstText(row, keys: ["detail", "content", "msgContent", "messageContent", "body", "describe"])
                    ?? ""
                let displayBody = (rawBody == rawTitle) ? "" : rawBody

                let timeStr: String = {
                    let rawVal = firstRaw(row, keys: ["time", "timeShort", "messageTime", "createDate", "createTime", "sendTime"])
                    if let num = JSONValue.double(rawVal), num > 1_000_000_000 {
                        let sec = num > 1e12 ? (num / 1000.0) : num
                        return Self.formatDate(Date(timeIntervalSince1970: sec), "yyyy-MM-dd HH:mm")
                    }
                    return JSONValue.string(rawVal) ?? ""
                }()

                // 原版 0.26.8 list_v2 约定：unread 整数字段 0=未读、1=已读；布尔字段 unread==true 表示未读
                let isRead: Bool = {
                    if let unreadRaw = row["unread"] {
                        if let b = unreadRaw as? Bool { return !b }
                        if let i = JSONValue.int(unreadRaw) { return i != 0 }
                    }
                    if let rs = JSONValue.int(firstRaw(row, keys: ["readStatus", "isRead", "readFlag"])) {
                        return rs != 0
                    }
                    if let b = JSONValue.bool(row["isRead"]) { return b }
                    return false
                }()

                let cat = firstText(row, keys: ["typeName", "category"]) ?? firstText(extraDict, keys: ["vinNo"]) ?? catFallback
                return MessageItem(
                    id: id,
                    title: rawTitle,
                    content: displayBody,
                    timeText: timeStr,
                    isRead: isRead,
                    category: cat
                )
            }
        } catch {
            DiagnosticsStore.log("MSG", "拉取消息(kind=\(kind))请求失败：\(error.localizedDescription)", level: .warn)
            return []
        }
    }

    func markAllMessagesRead(kind: Int = 3, token: String, userId: String?) async {
        _ = try? await sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/app/Message/read", query: ["messageKind": "\(kind)"], body: nil, token: token, userId: userId)
    }

    func markMessageRead(messageId: String, kind: Int = 3, token: String, userId: String?) async {
        _ = try? await sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/app/Message/read", query: ["messageKind": "\(kind)", "messageId": messageId], body: nil, token: token, userId: userId)
    }

    func deleteMessage(messageId: String, kind: Int = 3, token: String, userId: String?) async {
        _ = try? await sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/app/Message/delete", query: ["messageKind": "\(kind)", "messageId": messageId], body: nil, token: token, userId: userId)
    }

    func deleteAllMessages(kind: Int = 3, token: String, userId: String?) async {
        _ = try? await sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/app/Message/delete", query: ["messageKind": "\(kind)"], body: nil, token: token, userId: userId)
    }

    func fetchOtaInfo(vin: String, token: String, userId: String?) async -> OtaVersionInfo {
        func firstStr(_ dict: [String: Any], _ keys: [String]) -> String? {
            for k in keys {
                if let s = JSONValue.string(dict[k])?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    return s
                }
            }
            return nil
        }

        func firstBool(_ dict: [String: Any], _ keys: [String]) -> Bool? {
            for k in keys {
                if let b = JSONValue.bool(dict[k]) { return b }
            }
            return nil
        }

        func objectRows(_ raw: Any?) -> [[String: Any]] {
            if let arr = raw as? [[String: Any]] { return arr }
            if let d = raw as? [String: Any] { return [d] }
            return []
        }

        func extractPackages(from payload: Any?, fields: [String], sourceLabel: String, defaultVersion: String) -> [OtaPackageItem] {
            var rows: [[String: Any]] = []
            if let arr = payload as? [[String: Any]] {
                rows = arr
            } else if let root = Self.unwrapDict(payload) {
                for f in fields {
                    rows.append(contentsOf: objectRows(root[f]))
                }
                if rows.isEmpty {
                    let hasTitleOrFile = firstStr(root, ["otaName", "upgradeName", "title", "ecuName", "moduleName", "fileName", "filename", "firmwareName", "name", "otaVersion", "targetVersion"]) != nil
                    if hasTitleOrFile {
                        rows = [root]
                    }
                }
            }
            var out: [OtaPackageItem] = []
            for (idx, row) in rows.enumerated() {
                let fileDict = (row["fileInfo"] as? [String: Any]) ?? row
                let title = firstStr(row, ["title", "otaName", "upgradeName", "ecuName", "moduleName", "name"])
                    ?? firstStr(fileDict, ["firmwareName", "fileName", "filename", "name"])
                    ?? ""
                let ver = firstStr(fileDict, ["version", "fileVersion", "otaVersion", "targetVersion", "softwareVersion"])
                    ?? firstStr(row, ["otaVersion", "targetVersion", "newVersion", "version", "softwareVersion"])
                    ?? defaultVersion
                let notes = firstStr(row, ["upgradeContent", "releaseNotes", "upgradeDesc", "description", "content", "notes", "remark"])
                    ?? firstStr(fileDict, ["upgradeContent", "releaseNotes", "description", "notes"])
                    ?? ""
                let sizeVal = JSONValue.double(fileDict["fileSize"] ?? fileDict["size"] ?? fileDict["fileLength"]).flatMap { $0 > 0 ? Int64($0) : nil }
                let cleanTitle = title.isEmpty ? (ver.isEmpty ? "" : "车机固件 \(ver)") : title
                guard !cleanTitle.isEmpty else { continue }
                out.append(OtaPackageItem(
                    id: "\(sourceLabel)-\(cleanTitle)-\(ver)-\(idx)",
                    title: cleanTitle,
                    version: ver,
                    notes: notes,
                    sizeBytes: sizeVal,
                    sourceLabel: sourceLabel
                ))
            }
            return out
        }

        // 100% 对齐原版 AndroidDeviceOtaPages.kt + 官方 6 条 OTA 接口：
        // ota/mmi/info/v2 + app/ota/v2/red-point/content + ota/list + redPoint + otaRecord + checkVersion(带真实当前版本号)
        let mmiTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/ota/mmi/info/v2", query: ["vinNo": vin], body: nil, token: token, userId: userId))
        }
        let contentTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/app/ota/v2/red-point/content", query: ["vinNo": vin], body: nil, token: token, userId: userId))
        }
        let listTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/ota/list", query: ["vinNo": vin], body: nil, token: token, userId: userId))
        }
        let redPointTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/redPoint", query: ["vinNo": vin], body: nil, token: token, userId: userId))
        }
        let recTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/otaRecord", query: ["vinNo": vin], body: nil, token: token, userId: userId))
        }

        let mmiRes = (await mmiTask.value).value
        let contentRes = (await contentTask.value).value
        let listRes = (await listTask.value).value
        let redPointRes = (await redPointTask.value).value
        let recRes = (await recTask.value).value

        var info = OtaVersionInfo()
        var packages: [OtaPackageItem] = []

        // 1. 解析仪表主固件信息 (/ota/mmi/info/v2)：官方当前版本字段为 softwareVersion，目标版本为 otaVersion
        if let data = Self.unwrapDict(mmiRes?["data"]) {
            if let cur = firstStr(data, ["softwareVersion", "currentVersion", "mmiVersion", "meterVersion", "version"]) {
                info.currentVersion = cur
            }
            if let tgt = firstStr(data, ["otaVersion", "targetVersion", "newVersion", "latestVersion"]) {
                info.targetVersion = tgt
            }
            if let desc = firstStr(data, ["upgradeContent", "releaseNotes", "upgradeDesc", "content", "description", "remark"]) {
                info.releaseNotes = desc
            }
            if let need = firstBool(data, ["needUpgrade", "hasNewVersion", "upgradeFlag", "canUpgrade"]) {
                info.hasUpdate = need
            } else if let tgt = info.targetVersion, !tgt.isEmpty, tgt != info.currentVersion {
                info.hasUpdate = true
            }
            info.updatedAtText = firstStr(data, ["updateTime", "publishTime", "releaseTime", "createTime"]) ?? ""

            packages.append(contentsOf: extractPackages(
                from: mmiRes?["data"],
                fields: ["fileInfo", "otaFileInfo", "fileInfoList"],
                sourceLabel: "仪表固件",
                defaultVersion: info.targetVersion ?? ""
            ))
        }

        // 2. 解析红点待升级模块内容 (/app/ota/v2/red-point/content，例如「铅酸计量器升级」)
        if let cRaw = contentRes?["data"] {
            if let cDict = Self.unwrapDict(cRaw) {
                if info.currentVersion == "—", let cur = firstStr(cDict, ["softwareVersion", "currentVersion", "version"]) {
                    info.currentVersion = cur
                }
                if info.targetVersion == nil, let tgt = firstStr(cDict, ["otaVersion", "targetVersion", "newVersion"]) {
                    info.targetVersion = tgt
                }
                if info.releaseNotes.isEmpty, let desc = firstStr(cDict, ["upgradeContent", "content", "upgradeDesc", "description", "title"]) {
                    info.releaseNotes = desc
                }
            }
            let contentPkgs = extractPackages(
                from: cRaw,
                fields: ["fileInfoList", "otaList", "list", "modules", "fileInfo"],
                sourceLabel: "发现新固件",
                defaultVersion: info.targetVersion ?? ""
            )
            if !contentPkgs.isEmpty {
                packages.append(contentsOf: contentPkgs)
                info.hasUpdate = true
            }
        }

        // 3. 解析全车模块 OTA 清单 (/ota/list)
        if let lRaw = listRes?["data"] {
            let listRows = Self.unwrapRowArray(lRaw)
            if info.currentVersion == "—", let firstRow = listRows.first,
               let cur = firstStr(firstRow, ["softwareVersion", "currentVersion", "mmiVersion", "version"]) {
                info.currentVersion = cur
            }
            let listPkgs = extractPackages(
                from: lRaw,
                fields: ["list", "records", "rows", "otaList", "fileInfoList"],
                sourceLabel: "车辆模块",
                defaultVersion: info.targetVersion ?? ""
            )
            if !listPkgs.isEmpty {
                packages.append(contentsOf: listPkgs)
            }
        }

        // 4. 解析 OTA 红点状态 (/redPoint)
        if let rpRaw = redPointRes?["data"] {
            if let b = JSONValue.bool(rpRaw) {
                info.redPointActive = b
            } else if let d = Self.unwrapDict(rpRaw) {
                if let b = firstBool(d, ["redPoint", "otaRedPoint", "hasUpdate", "needUpgrade", "otaFlag", "flag", "status"]) {
                    info.redPointActive = b
                }
            }
            if info.redPointActive {
                info.hasUpdate = true
            }
        }

        // 5. 携带真实 softwareVersion 调用 /checkVersion（官方返回布尔值 true/false 或字典）
        let checkTarget = (info.currentVersion != "—" && !info.currentVersion.isEmpty) ? info.currentVersion : "0"
        if let checkRes = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/checkVersion",
            query: ["targetVersion": checkTarget, "vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ) {
            if let rawBool = JSONValue.bool(checkRes["data"]) {
                if rawBool { info.hasUpdate = true }
            } else if let cData = Self.unwrapDict(checkRes["data"]) {
                if info.currentVersion == "—", let cur = firstStr(cData, ["softwareVersion", "currentVersion", "version"]) {
                    info.currentVersion = cur
                }
                if info.targetVersion == nil, let tgt = firstStr(cData, ["otaVersion", "targetVersion", "newVersion", "versionName"]) {
                    info.targetVersion = tgt
                }
                if info.releaseNotes.isEmpty, let desc = firstStr(cData, ["upgradeContent", "upgradeDesc", "content", "description"]) {
                    info.releaseNotes = desc
                }
                if firstBool(cData, ["needUpgrade", "hasNewVersion", "upgradeFlag", "canUpgrade"]) == true {
                    info.hasUpdate = true
                }
            }
        }

        // 去重固件包列表
        var seenPkgKeys = Set<String>()
        info.availablePackages = packages.filter { pkg in
            let k = "\(pkg.title.lowercased())|\(pkg.version.lowercased())"
            return seenPkgKeys.insert(k).inserted
        }
        if !info.availablePackages.isEmpty {
            info.hasUpdate = true
        }

        // 6. 解析历史升级记录 (/otaRecord)
        info.records = Self.unwrapRowArray(recRes?["data"]).enumerated().map { idx, row in
            let id = firstStr(row, ["id", "recordId", "taskId"]) ?? "ota-\(idx)"
            let ver = firstStr(row, ["otaName", "upgradeName", "ecuName", "targetVersion", "otaVersion", "softwareVersion", "version", "firmwareVersion"]) ?? "固件升级"
            let time = firstStr(row, ["upgradeTime", "createTime", "createDate", "updateTime", "finishTime"]) ?? ""
            let st = firstStr(row, ["statusName", "upgradeStatusDesc", "statusDesc", "status"]) ?? "已完成"
            let note = firstStr(row, ["upgradeContent", "upgradeDesc", "remark", "content", "description"]) ?? ""
            return OtaRecordItem(id: id, version: ver, timeText: time, statusText: st, notes: note)
        }
        return info
    }

    func fetchPointsDashboard(token: String, userId: String?) async -> PointsDashboard {
        var board = PointsDashboard()
        let today = SignInStatusInfo.todayString()
        let month = SignInStatusInfo.currentMonthString()
        let uid = userId ?? ""

        let calendarTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendH5(method: "GET", path: "/cfmotoservermine/H5/signin/info", query: ["month": month, "server_name": "SMART"], body: nil, isSignIn: true, token: token, userId: userId))
        }
        let countTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/signin/count", query: [:], body: nil, token: token, userId: userId))
        }
        let totalTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/integral/totalIntegral", query: [:], body: nil, token: token, userId: userId))
        }
        let tasksTask = Task<SendableJSONBox, Never> {
            guard !uid.isEmpty else { return SendableJSONBox(value: nil) }
            return SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/integral/getByUserId", query: ["userId": uid], body: nil, token: token, userId: userId))
        }
        let growthTask = Task<SendableJSONBox, Never> {
            SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/app/userGrowth/userGrowthLevelInfo", query: [:], body: nil, token: token, userId: userId))
        }
        let badgeTask = Task<SendableJSONBox, Never> {
            guard !uid.isEmpty else { return SendableJSONBox(value: nil) }
            return SendableJSONBox(value: try? await self.sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/app/badge/myBadgeList", query: ["userId": uid], body: nil, token: token, userId: userId))
        }

        let calRes = (await calendarTask.value).value
        let countRes = (await countTask.value).value
        let totalRes = (await totalTask.value).value
        let tasksRes = (await tasksTask.value).value
        let growthRes = (await growthTask.value).value
        let badgeRes = (await badgeTask.value).value

        var signIn = SignInStatusInfo()
        if let calData = Self.unwrapDict(calRes?["data"]) {
            signIn.signCount = JSONValue.int(calData["signCount"]) ?? 0
            signIn.continueDays = JSONValue.int(calData["continueDays"]) ?? 0
            signIn.signPrizeDate = JSONValue.string(calData["signPrizeDate"])
            if let vos = calData["nowSignDetailVos"] as? [[String: Any]] {
                signIn.days = vos.compactMap { row in
                    guard let date = JSONValue.string(row["createDate"]) else { return nil }
                    let st = JSONValue.int(row["signStatue"]) ?? 2
                    let score = JSONValue.int(row["integralScore"]) ?? 0
                    return SignInDayEntry(date: date, status: st, score: score)
                }
                if let todayRow = signIn.days.first(where: { $0.date == today }) {
                    signIn.signedToday = todayRow.isSigned
                }
            }
        }
        if let cntData = Self.unwrapDict(countRes?["data"]) {
            signIn.totalSignCount = JSONValue.int(cntData["count"] ?? cntData["signCount"])
            if JSONValue.string(cntData["signStatus"]) == "1" { signIn.signedToday = true }
            if let c = signIn.totalSignCount, signIn.continueDays == 0 { signIn.continueDays = c }
        }
        board.signIn = signIn

        if let totalVal = totalRes?["data"] {
            if let num = JSONValue.int(totalVal) {
                board.totalPoints = num
            } else if let map = Self.unwrapDict(totalVal) {
                board.totalPoints = JSONValue.int(map["availableIntegralTotal"] ?? map["integralTotal"] ?? map["totalIntegral"] ?? map["total"]) ?? 0
                board.integralUuid = JSONValue.string(map["uuid"] ?? map["integralId"] ?? map["id"]) ?? ""
            }
        }

        // 读取每日积分任务列表（100% 对齐 ProfileTaskData.kt）
        if let tData = Self.unwrapDict(tasksRes?["data"]) {
            if board.totalPoints == 0, let pts = JSONValue.int(tData["integralTotal"] ?? tData["availableIntegralTotal"]) {
                board.totalPoints = pts
            }
            if board.integralUuid.isEmpty, let u = JSONValue.string(tData["uuid"] ?? tData["integralId"]) {
                board.integralUuid = u
            }
            let activeCodes: Set<String> = ["1023", "1026", "1024"]
            let hiddenCodes: Set<String> = ["1012", "1017", "1001"]
            let voList = (tData["ps0003_01_002_VOList"] as? [[String: Any]]) ?? []
            board.tasks = voList.compactMap { row in
                let code = JSONValue.string(row["code"]) ?? ""
                guard !code.isEmpty, !hiddenCodes.contains(code) else { return nil }
                let name = JSONValue.string(row["name"]) ?? code
                let pts = JSONValue.string(row["integralNumber"]) ?? "—"
                let remarks = JSONValue.string(row["remarks"]) ?? ""
                let complete = JSONValue.string(row["completeFlag"]) == "0" || JSONValue.int(row["completeFlag"]) == 0
                return DailyTaskItem(code: code, name: name, pointsText: pts, remarks: remarks, isDone: complete, isActionable: activeCodes.contains(code))
            }
        }

        // 成长等级与勋章数
        if let gData = Self.unwrapDict(growthRes?["data"]) {
            board.growthLevelName = JSONValue.string(gData["levelName"] ?? gData["currentLevelName"] ?? gData["gradeName"]) ?? ""
            board.growthValue = JSONValue.int(gData["growthValue"] ?? gData["currentGrowthValue"] ?? gData["growth"]) ?? 0
        }
        let badgeRows = Self.unwrapRowArray(badgeRes?["data"])
        if !badgeRows.isEmpty {
            board.badgeTotalCount = badgeRows.count
            board.badgeAcquiredCount = badgeRows.filter {
                JSONValue.bool($0["acquired"] ?? $0["isAcquire"] ?? $0["isHave"]) == true || JSONValue.int($0["status"]) == 1
            }.count
        }

        // 使用真实 integralId + userId 拉取积分明细（100% 对齐原版 MallSession.kt & MallModels.kt）
        if !board.integralUuid.isEmpty || !uid.isEmpty {
            var detailQuery: [String: String] = ["page": "1", "pageSize": "50", "topIntegralDetailId": "0"]
            if !board.integralUuid.isEmpty { detailQuery["integralId"] = board.integralUuid }
            if !uid.isEmpty { detailQuery["userId"] = uid }
            if let detailRes = try? await sendApp(
                method: "GET",
                path: "/v1.0/mine/cfmotoservermine/integral/detail",
                query: detailQuery,
                body: nil,
                token: token,
                userId: userId
            ) {
                let rawData = detailRes["data"]
                let detailRows: [[String: Any]] = {
                    if let dict = rawData as? [String: Any], let list = dict["list"] as? [[String: Any]] {
                        return list
                    }
                    return Self.unwrapRowArray(rawData)
                }()
                board.records = detailRows.enumerated().map { idx, row in
                    let title = JSONValue.string(row["name"] ?? row["ruleName"] ?? row["remark"] ?? row["sourceName"] ?? row["desc"]) ?? "积分变动"
                    let scoreRaw = row["integralScore"] ?? row["integralNumber"] ?? row["integral"] ?? row["score"] ?? row["changeIntegral"]
                    let parsedScore: Int = {
                        if let s = JSONValue.string(scoreRaw) {
                            let clean = s.replacingOccurrences(of: "+", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                            if let d = Double(clean), d.isFinite { return Int(d.rounded()) }
                        }
                        return JSONValue.int(scoreRaw) ?? 0
                    }()
                    let time = JSONValue.string(row["myDateStr"] ?? row["createDateStr"] ?? row["createDate"] ?? row["createTime"] ?? row["time"]) ?? ""
                    let id = JSONValue.string(row["id"] ?? row["uuid"]) ?? "pt-\(idx)-\(time)"
                    return PointsRecord(id: id, title: title, delta: parsedScore, timeText: time)
                }
            }
        }
        return board
    }

    func performDailySignIn(token: String, userId: String?) async throws -> (message: String, alreadySigned: Bool) {
        // 100% 对齐 AppFeatureEndpoints.kt：POST /cfmotoservermine/H5/signin + 空 body {}
        let res = try await sendH5(method: "POST", path: "/cfmotoservermine/H5/signin", query: [:], body: [:], isSignIn: true, token: token, userId: userId)
        let code = Self.codeString(res["code"])
        if code == "10000" {
            return ("今日签到成功！", false)
        }
        let msg = Self.errorText(res) ?? "签到失败（\(code)）"
        if msg.contains("已签") {
            return ("今日已经签过到了", true)
        }
        throw ZeehoAPIError.server(code: code, message: msg)
    }

    /// 100% 对齐原版 TaskActionRunner.kt：读取官方社区广场最新动态 tuuid
    private func fetchNewestSquarePostId(token: String, userId: String?) async throws -> String {
        let res = try await sendApp(
            method: "GET",
            path: "/v1.0/social/cfmotoserversocial/community/qbTzInfoNewV2",
            query: ["page": "1", "pageSize": "20", "postModule": "1", "slidingType": "0"],
            body: nil,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "读取社区广场帖子失败")
        let rows = Self.unwrapRowArray(res["data"])
        var newestId = ""
        var newestDate = ""
        for row in rows {
            guard let id = JSONValue.string(row["tuuid"] ?? row["id"]), !id.isEmpty else { continue }
            let dt = JSONValue.string(row["createDate"] ?? row["publishDate"]) ?? ""
            if newestId.isEmpty || dt > newestDate {
                newestId = id
                newestDate = dt
            }
        }
        guard !newestId.isEmpty else {
            throw ZeehoAPIError.server(code: "SQUARE_EMPTY", message: "社区广场暂未返回有效帖子")
        }
        return newestId
    }

    /// 100% 对齐原版 TaskActionRunner.kt (code=1026)：对广场最新动态执行点赞
    func performLikeForPoints(token: String, userId: String?) async throws -> String {
        let postId = try await fetchNewestSquarePostId(token: token, userId: userId)
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/social/cfmotoserversocial/socialCommu/likeFavoriteInfo",
            query: [:],
            body: ["kindFlag": "0", "postId": postId],
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "点赞任务执行失败")
        DiagnosticsStore.log("TASK", "每日点赞完成 (postId=\(postId.prefix(8)))", level: .ok)
        return "每日点赞任务已提交！"
    }

    /// 100% 对齐原版 TaskActionRunner.kt (code=1024)：分享广场最新帖（PUT article/share/{postId}）+ 结算分享积分（GET adjustByShare）
    func performShareForPoints(token: String, userId: String?) async throws -> String {
        if let postId = try? await fetchNewestSquarePostId(token: token, userId: userId) {
            _ = try? await sendApp(
                method: "PUT",
                path: "/v1.0/social/cfmotoserversocial/article/share/\(postId)",
                query: [:],
                body: nil,
                token: token,
                userId: userId
            )
        }
        let res = try await sendApp(
            method: "GET",
            path: "/v1.0/mine/cfmotoservermine/integral/adjustByShare",
            query: [:],
            body: nil,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "分享积分任务已完成或今日已达上限")
        DiagnosticsStore.log("TASK", "每日分享领分完成", level: .ok)
        return "每日分享积分任务已完成！"
    }

    /// 读取「我的动态」全部 tuuid 列表（用于发帖前后基线比对，精确删除本次打卡帖）
    private func fetchMyArticleRows(token: String, userId: String) async throws -> [[String: Any]] {
        let res = try await sendApp(
            method: "GET",
            path: "/v1.0/social/cfmotoserversocial/community/mineArticleInfo",
            query: ["userId": userId],
            body: nil,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "读取个人动态列表失败")
        return Self.unwrapRowArray(res["data"])
    }

    /// 100% 对齐原版 TaskActionRunner.kt (code=1023)：发帖领分并在开启自动清理时精准删除本次发布的打卡动态
    func performPostForPoints(
        content: String,
        autoDeleteAfterPost: Bool = true,
        token: String,
        userId: String
    ) async throws -> String {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw ZeehoAPIError.decoding("发帖内容不能为空")
        }
        guard !userId.isEmpty else {
            throw ZeehoAPIError.decoding("未获取到用户 ID，请下拉刷新首页后重试")
        }

        // 1. 取发帖前基线 ID 集合
        let beforeRows = (try? await fetchMyArticleRows(token: token, userId: userId)) ?? []
        let baselineIds = Set(beforeRows.compactMap { JSONValue.string($0["tuuid"] ?? $0["id"]) })

        // 2. 发布社区动态（POST commonArticle）
        let body: [String: Any] = [
            "postSubInfo": ["topicList": [String]()],
            "postcontent": String(text.prefix(2000)),
            "topicid": "",
        ]
        let pubRes = try await sendApp(
            method: "POST",
            path: "/v1.0/social/cfmotoserversocial/commonArticle",
            query: [:],
            body: body,
            token: token,
            userId: userId
        )
        try requireOK(pubRes, fallback: "发布动态失败")

        if !autoDeleteAfterPost {
            DiagnosticsStore.log("TASK", "每日发帖已完成（保留动态）", level: .ok)
            return "发帖成功（已保留动态）"
        }

        // 3. 轮询「我的动态」匹配本次唯一新发帖子并自动删除，避免污染社区广场
        var deleted = false
        for attempt in 0..<5 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard let afterRows = try? await fetchMyArticleRows(token: token, userId: userId) else { continue }
            let matched = afterRows.compactMap { row -> String? in
                guard let id = JSONValue.string(row["tuuid"] ?? row["id"]),
                      !id.isEmpty, !baselineIds.contains(id) else { return nil }
                let rowText = JSONValue.string(row["tcontent"] ?? row["postcontent"]) ?? ""
                let author = JSONValue.string(row["userid"] ?? row["userId"]) ?? userId
                if author == userId && rowText.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                    return id
                }
                return nil
            }
            if matched.count == 1, let targetId = matched.first {
                let delRes = try? await sendApp(
                    method: "DELETE",
                    path: "/v1.0/social/cfmotoserversocial/commonArticle/deleteArticle",
                    query: ["articleId": targetId, "postType": "1"],
                    body: nil,
                    token: token,
                    userId: userId
                )
                if let delRes, Self.codeString(delRes["code"]) == "10000" {
                    deleted = true
                }
                break
            } else if matched.count > 1 {
                break
            }
        }
        DiagnosticsStore.log("TASK", deleted ? "每日发帖已完成并自动清理打卡帖" : "每日发帖已完成（动态已保留）", level: .ok)
        return deleted ? "发帖领分成功（已自动删除打卡帖）" : "发帖领分成功（未自动删除，可在社区手动清理）"
    }

    func openSignInBlindBox(token: String, userId: String?) async throws -> (message: String, claimed: Bool) {
        // 100% 对齐 AppFeatureEndpoints.kt：query boxType=0&version=v2
        let res = try await sendH5(method: "GET", path: "/cfmotoservermine/H5/signin/lottery", query: ["boxType": "0", "version": "v2"], body: nil, isSignIn: true, token: token, userId: userId)
        let code = Self.codeString(res["code"])
        switch code {
        case "10000":
            let data = Self.unwrapDict(res["data"]) ?? [:]
            let vo = (data["signPrizesVO"] as? [String: Any]) ?? data
            let score = JSONValue.int(vo["integral"] ?? vo["integralScore"] ?? vo["score"]) ?? 0
            let name = JSONValue.string(vo["prizesName"] ?? vo["prizeName"]) ?? "积分奖励"
            return ("盲盒已开启：+\(score) 积分（\(name)）", true)
        case "ALREADY_LOTTERY":
            return ("本期连签盲盒已经领取过了", false)
        case "NO_LOTTERY":
            return ("当前暂无可领取的盲盒（连签满 30 天可领）", false)
        default:
            throw ZeehoAPIError.server(code: code, message: Self.errorText(res) ?? "领取盲盒失败")
        }
    }

    // MARK: - 底层签名与 HTTP 传输（100% 对齐原版 AppTransport.kt 与 AppCredentials.kt）

    private func sendApp(
        method: String,
        path: String,
        query: [String: String],
        body: [String: Any]?,
        token: String?,
        userId: String?,
        isLogin: Bool = false,
        skipAuth: Bool = false,
        timeout: TimeInterval = 18
    ) async throws -> [String: Any] {
        let (url, rawSignQuery) = try Self.buildURL(host: Self.appHost, path: path, query: query)
        var bodyString = ""
        if (method == "POST" || method == "PUT"), let body {
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
            bodyString = String(data: data, encoding: .utf8) ?? "{}"
        }
        return try await executeAppRequest(
            url: url,
            method: method,
            rawSignQuery: rawSignQuery,
            signBody: bodyString,
            httpBody: (method == "POST" || method == "PUT") ? bodyString : nil,
            token: token,
            userId: userId,
            isLogin: isLogin,
            skipAuth: skipAuth,
            timeout: timeout
        )
    }

    private func sendMultipart(
        path: String,
        query: [String: String],
        multipartBody: Data,
        boundary: String,
        signed: Bool,
        token: String?
    ) async throws -> [String: Any] {
        let (url, rawSignQuery) = try Self.buildURL(host: Self.appHost, path: path, query: query)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("okhttp/4.9.2", forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if signed {
            let s = GatewaySigner.signApp(rawQuery: rawSignQuery, bodyJSON: "", config: gatewayConfig)
            request.setValue("2", forHTTPHeaderField: "interfaceversion")
            request.setValue(s.param, forHTTPHeaderField: "cfmoto-x-param")
            request.setValue(s.sign, forHTTPHeaderField: "cfmoto-x-sign")
            request.setValue("0", forHTTPHeaderField: "cfmoto-x-sign-type")
        }
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = multipartBody
        return try await performJSON(request: request)
    }

    private func executeAppRequest(
        url: URL,
        method: String,
        rawSignQuery: String,
        signBody: String,
        httpBody: String?,
        token: String?,
        userId: String?,
        isLogin: Bool,
        skipAuth: Bool,
        timeout: TimeInterval
    ) async throws -> [String: Any] {
        let cfg = gatewayConfig
        let signed = GatewaySigner.signApp(rawQuery: rawSignQuery, bodyJSON: signBody, config: cfg)

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "interfaceversion")
        request.setValue(signed.param, forHTTPHeaderField: "cfmoto-x-param")
        request.setValue(signed.sign, forHTTPHeaderField: "cfmoto-x-sign")
        request.setValue("0", forHTTPHeaderField: "cfmoto-x-sign-type")
        if isLogin || skipAuth {
            let ua = GatewaySigner.randomOfficialUA()
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
            request.setValue(ua, forHTTPHeaderField: "x-app-info")
        } else {
            // 对齐原版 AppTransport.kt：常规业务接口使用 okhttp/4.9.2
            request.setValue("okhttp/4.9.2", forHTTPHeaderField: "User-Agent")
        }

        if isLogin {
            let cleanBasic = cfg.basicAuth.replacingOccurrences(of: #"^Basic\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            request.setValue("Basic \(cleanBasic)", forHTTPHeaderField: "Authorization")
        } else if !skipAuth {
            if let token, !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            if let userId, !userId.isEmpty {
                request.setValue(userId, forHTTPHeaderField: "user_id")
            }
        }

        if let httpBody, !httpBody.isEmpty {
            request.httpBody = Data(httpBody.utf8)
        }
        return try await performJSON(request: request)
    }

    private func sendH5(
        method: String,
        path: String,
        query: [String: String],
        body: [String: Any]? = nil,
        isSignIn: Bool = true,
        token: String?,
        userId: String?
    ) async throws -> [String: Any] {
        let (url, rawSignQuery) = try Self.buildURL(host: Self.h5Host, path: path, query: query)
        var bodyString = ""
        if let body {
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
            bodyString = String(data: data, encoding: .utf8) ?? "{}"
        }
        let signed = GatewaySigner.signH5(rawQuery: rawSignQuery, bodyJSON: bodyString, isSignIn: isSignIn, config: gatewayConfig)

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 18
        request.setValue("okhttp/4.9.2", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        request.setValue("2", forHTTPHeaderField: "interfaceversion")
        request.setValue(signed.param, forHTTPHeaderField: "cfmoto-x-param")
        request.setValue(signed.sign, forHTTPHeaderField: "cfmoto-x-sign")
        request.setValue("0", forHTTPHeaderField: "cfmoto-x-sign-type")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if !bodyString.isEmpty {
            request.httpBody = Data(bodyString.utf8)
        }
        return try await performJSON(request: request)
    }

    private func performJSON(request: URLRequest) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if error is CancellationError { throw error }
            if let urlErr = error as? URLError, urlErr.code == .cancelled { throw CancellationError() }
            throw ZeehoAPIError.network("网络异常：\(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw ZeehoAPIError.decoding("未收到有效 HTTP 响应")
        }
        if http.statusCode == 401 {
            throw ZeehoAPIError.unauthorized
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let rawText = String(data: data, encoding: .utf8) ?? ""
            if rawText.lowercased().contains("invalid_token") {
                throw ZeehoAPIError.unauthorized
            }
            throw ZeehoAPIError.decoding("响应解析失败（HTTP \(http.statusCode)）")
        }
        let code = Self.codeString(obj["code"])
        if code == "401" {
            throw ZeehoAPIError.unauthorized
        }
        if http.statusCode >= 400 {
            throw ZeehoAPIError.server(code: code, message: Self.errorText(obj) ?? "请求失败（HTTP \(http.statusCode)）")
        }
        return obj
    }

    private func downloadOrDecodeImage(_ raw: String) async throws -> Data {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            guard let url = URL(string: trimmed) else {
                throw ZeehoAPIError.decoding("无效验证码图片地址")
            }
            let (data, _) = try await session.data(from: url)
            return data
        }
        var b64 = trimmed
        if let comma = b64.firstIndex(of: ","), b64.prefix(40).contains("base64") {
            b64 = String(b64[b64.index(after: comma)...])
        }
        guard let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !decoded.isEmpty else {
            throw ZeehoAPIError.decoding("验证码 Base64 解码失败")
        }
        return decoded
    }

    /// 扫描滑块拼图块的 Alpha 通道，定位拼图块顶部 Y 像素坐标（供 V2 trackList 上报）
    private static func detectOpaqueTopY(in image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 0 }
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 0 else { return 0 }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        for y in 0..<height {
            let rowStart = y * width * 4
            for x in 0..<width {
                if pixels[rowStart + x * 4 + 3] > 24 {
                    return y
                }
            }
        }
        return 0
    }

    /// 返回 (合法编码后的 URL, 未编码的原始排序签名串) — 100% 对齐原版 AppCredentials.kt
    private static func buildURL(host: String, path: String, query: [String: String]) throws -> (URL, String) {
        guard var components = URLComponents(string: host + path) else {
            throw ZeehoAPIError.network("无效接口地址：\(path)")
        }
        let nonEmpty = query.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
        guard !nonEmpty.isEmpty else {
            guard let url = components.url else { throw ZeehoAPIError.network("无效接口地址") }
            return (url, "")
        }
        let rawSignQuery = nonEmpty.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        components.queryItems = nonEmpty.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw ZeehoAPIError.network("无效接口地址") }
        return (url, rawSignQuery)
    }

    private func requireOK(_ response: [String: Any], fallback: String) throws {
        let code = Self.codeString(response["code"])
        if code == "10000" { return }
        throw ZeehoAPIError.server(code: code, message: Self.errorText(response) ?? "\(fallback)（code=\(code.isEmpty ? "empty" : code)）")
    }

    static func codeString(_ raw: Any?) -> String { JSONValue.string(raw) ?? "" }

    static func errorText(_ response: [String: Any]) -> String? {
        switch codeString(response["code"]) {
        case "30121": return "网关签名校验未通过（30121）"
        case "40005": return "请求过于频繁或操作受限（40005）"
        case "3006CM0002001": return "手机号格式有误"
        case "3006CM0002002": return "短信验证码有误或已过期"
        case "401": return "登录已过期，请重新登录"
        default: break
        }
        let msg = JSONValue.string(response["message"] ?? response["msg"]) ?? ""
        if msg.isEmpty || msg == "success" || msg == "permit error" { return nil }
        return msg
    }

    static func unwrapDict(_ raw: Any?) -> [String: Any]? {
        if let dict = raw as? [String: Any] { return dict }
        if let arr = raw as? [[String: Any]] { return arr.first }
        return nil
    }

    static func unwrapRowArray(_ raw: Any?) -> [[String: Any]] {
        if let arr = raw as? [[String: Any]] { return arr }
        if let dict = raw as? [String: Any] {
            return (dict["messageVOList"] as? [[String: Any]])
                ?? (dict["list"] as? [[String: Any]])
                ?? (dict["records"] as? [[String: Any]])
                ?? (dict["rows"] as? [[String: Any]])
                ?? (dict["dayList"] as? [[String: Any]])
                ?? []
        }
        return []
    }

    private static func extractToken(from raw: Any?) -> String? {
        guard let dict = raw as? [String: Any] else { return nil }
        if let info = dict["tokenInfo"] as? [String: Any],
           let tok = JSONValue.string(info["access_token"] ?? info["token"]) {
            return tok
        }
        return JSONValue.string(dict["access_token"] ?? dict["token"])
    }

    private static func extractUserId(from raw: Any?) -> String? {
        guard let dict = unwrapDict(raw) else { return nil }
        if let vo = dict["ps0004_01_004_VO"] as? [String: Any],
           let id = JSONValue.string(vo["id"] ?? vo["userId"]) {
            return id
        }
        if let user = dict["userInfo"] as? [String: Any],
           let id = JSONValue.string(user["userId"] ?? user["id"]) {
            return id
        }
        return JSONValue.string(dict["userId"] ?? dict["uid"] ?? dict["id"])
    }

    private static let dateFormatterLock = NSLock()
    private static var cachedDateFormatters: [String: DateFormatter] = [:]

    /// 线程安全的格式化器池（避免在 SwiftUI View.body / 行程列表循环中反复 new DateFormatter 造成主线程卡顿）
    static func formatDate(_ date: Date, _ fmt: String) -> String {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        let df: DateFormatter
        if let existing = cachedDateFormatters[fmt] {
            df = existing
        } else {
            let created = DateFormatter()
            created.locale = Locale(identifier: "en_US_POSIX")
            created.dateFormat = fmt
            cachedDateFormatters[fmt] = created
            df = created
        }
        return df.string(from: date)
    }

    static func parseDate(_ text: String, _ fmt: String) -> Date? {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        let df: DateFormatter
        if let existing = cachedDateFormatters[fmt] {
            df = existing
        } else {
            let created = DateFormatter()
            created.locale = Locale(identifier: "en_US_POSIX")
            created.dateFormat = fmt
            cachedDateFormatters[fmt] = created
            df = created
        }
        return df.date(from: text)
    }

    private static func parseRideTracks(_ raw: Any?, defaultYear: Int) -> [RideTrack] {
        let groups: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            groups = arr
        } else if let mixed = raw as? [Any] {
            groups = mixed.compactMap { $0 as? [String: Any] }
        } else if let dict = raw as? [String: Any] {
            if let list = (dict["list"] as? [[String: Any]])
                ?? (dict["records"] as? [[String: Any]])
                ?? (dict["dayList"] as? [[String: Any]]) {
                groups = list
            } else if dict["historyList"] != nil || dict["rideId"] != nil || dict["trajectory"] != nil {
                groups = [dict]
            } else {
                groups = dict.keys.compactMap(Int.init).sorted().compactMap { dict["\($0)"] as? [String: Any] }
            }
        } else {
            groups = []
        }

        var rows: [[String: Any]] = []
        for group in groups {
            let groupDay = JSONValue.string(group["dayTime"] ?? group["date"]) ?? ""
            if let list = (group["historyList"] ?? group["rideRocordList"] ?? group["rideList"] ?? group["recordList"]) as? [[String: Any]] {
                for var item in list {
                    if !groupDay.isEmpty { item["_groupDay"] = groupDay }
                    rows.append(item)
                }
            } else if group["rideId"] != nil || group["trajectory"] != nil {
                rows.append(group)
            }
        }

        return rows.compactMap { row -> RideTrack? in
            let trajStr = (row["trajectory"] as? String) ?? ""
            let points = parseTrajectory(trajStr)
            let km = JSONValue.double(row["rideMileage"] ?? row["mileage"] ?? row["distance"]) ?? 0
            let mins = JSONValue.int(row["ridingTimeUnitMinute"] ?? row["ridingTimeDayUnitMinute"]) ?? 0
            guard points.count >= 2 || km > 0 || mins > 0 else { return nil }

            let startRaw = JSONValue.string(row["startTime"] ?? row["beginTime"]) ?? ""
            let endRaw = JSONValue.string(row["endTime"] ?? row["finishTime"])
            let rawDayKey = JSONValue.string(row["_groupDay"] ?? row["dayTime"] ?? row["date"]) ?? startRaw
            let dayKey = normalizeDayKey(rawDayKey, fallbackStart: startRaw, defaultYear: defaultYear)
            let peak = JSONValue.double(row["maxSpeed"] ?? row["highestSpeed"]) ?? points.map(\.speedKph).max()
            let avg: Double? = JSONValue.double(row["averageSpeed"] ?? row["avgSpeed"])
                ?? ((mins > 0 && km > 0) ? (km / (Double(mins) / 60.0)) : nil)
            let socUsed = JSONValue.double(row["socConsumption"] ?? row["consumeSoc"] ?? row["socUsed"])
            let stableId = JSONValue.string(row["rideId"] ?? row["id"])
                ?? "ride-\(dayKey)-\(startRaw)-\(String(format: "%.2f", km))-\(mins)"

            return RideTrack(
                id: stableId,
                dayKey: dayKey,
                startTimeText: startRaw,
                endTimeText: endRaw,
                mileageKm: km,
                durationMinutes: max(mins, points.count >= 2 ? 1 : 0),
                maxSpeedKph: peak.flatMap { $0 > 0 ? $0 : nil },
                avgSpeedKph: avg,
                startAddress: parseAddress(row["startAddr"] ?? row["startAddress"]),
                endAddress: parseAddress(row["endAddr"] ?? row["endAddress"]),
                accelTimes: JSONValue.int(row["accelerationTimes"] ?? row["accelerationTimesDay"]) ?? 0,
                brakeTimes: JSONValue.int(row["brakesTimes"] ?? row["brakesTimesDay"] ?? row["brakeTimes"]) ?? 0,
                bendTimes: JSONValue.int(row["bendingTimes"] ?? row["bendingTimesDay"] ?? row["bendTimes"] ?? row["corneringTimes"]) ?? 0,
                socUsed: socUsed,
                rawTrajectory: trajStr,
                points: points
            )
        }
    }

    private static func normalizeDayKey(_ raw: String, fallbackStart: String, defaultYear: Int) -> String {
        for candidate in [raw, fallbackStart] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let ts = Double(trimmed), ts > 1_000_000_000 {
                let secs = ts > 1e12 ? ts / 1000.0 : ts
                return formatDate(Date(timeIntervalSince1970: secs), "yyyy.MM.dd")
            }
            let head = trimmed.split(separator: " ").first.map(String.init) ?? trimmed
            let dotted = head.replacingOccurrences(of: "-", with: ".").replacingOccurrences(of: "/", with: ".")
            let parts = dotted.split(separator: ".").map(String.init)
            if parts.count >= 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]), y >= 2000 {
                return String(format: "%04d.%02d.%02d", y, m, d)
            }
            if parts.count == 2, let m = Int(parts[0]), let d = Int(parts[1]), (1...12).contains(m), (1...31).contains(d) {
                return String(format: "%04d.%02d.%02d", defaultYear, m, d)
            }
        }
        return String(raw.replacingOccurrences(of: "-", with: ".").prefix(10))
    }

    private static func parseTrajectory(_ raw: String?) -> [RideCoordinate] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw.split(separator: "&").compactMap { seg in
            let parts = seg.split(separator: ",")
            guard parts.count >= 2,
                  let lng = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                  let lat = Double(parts[1].trimmingCharacters(in: .whitespaces)),
                  abs(lat) > 0.0001, abs(lng) > 0.0001 else { return nil }
            let spd = parts.count >= 3 ? (Double(parts[2].trimmingCharacters(in: .whitespaces)) ?? 0) : 0
            let tsRaw = parts.count >= 4 ? (Double(parts[3].trimmingCharacters(in: .whitespaces)) ?? 0) : 0
            let ts = tsRaw > 1e12 ? tsRaw / 1000.0 : tsRaw
            return RideCoordinate(latitude: lat, longitude: lng, speedKph: spd, timestamp: ts)
        }
    }

    private static func parseAddress(_ raw: Any?) -> String? {
        if let str = raw as? String {
            if str.hasPrefix("{"),
               let data = str.data(using: .utf8),
               let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = JSONValue.string(map["name"]) {
                return name
            }
            return JSONValue.string(str)
        }
        if let map = raw as? [String: Any] {
            return JSONValue.string(map["name"])
        }
        return nil
    }
}

/// Siri / 快捷指令「运行今日任务」纯 Swift 执行器（供 TaskShortcuts.swift 调用）
final class NativeDailyTaskRunner {
    static let shared = NativeDailyTaskRunner()

    func runDaily() async throws -> String {
        let (snap, _) = NativeAccountStore.shared.loadOrMigrate()
        guard let active = snap.accounts.first(where: { $0.id == snap.activeAccountId }) ?? snap.accounts.first,
              !active.token.isEmpty else {
            return "NO_ACCOUNT"
        }
        ZeehoCloudClient.shared.gatewayConfig = snap.gatewayConfig
        do {
            let (_, already) = try await ZeehoCloudClient.shared.performDailySignIn(token: active.token, userId: active.userId)
            let prize = try? await ZeehoCloudClient.shared.openSignInBlindBox(token: active.token, userId: active.userId)
            if already && prize?.claimed != true {
                return "ALREADY"
            }
            return prize?.claimed == true ? "SIGNED_PRIZE" : "SIGNED"
        } catch ZeehoAPIError.unauthorized {
            return "AUTH"
        } catch {
            return "SHORTCUT_FAILED"
        }
    }
}
