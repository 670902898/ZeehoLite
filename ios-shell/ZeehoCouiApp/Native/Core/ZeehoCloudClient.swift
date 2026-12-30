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
            path: "/v1.0/mine/cfmotoservermine/user/user_info",
            query: ["userId": userId],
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

    func bindVehicle(frameNo: String, realName: String, idNumber: String, phone: String, token: String, userId: String?) async throws {
        let body: [String: Any] = [
            "frameNo": frameNo.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "realName": realName.trimmingCharacters(in: .whitespacesAndNewlines),
            "idNumber": idNumber.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "phone": phone.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        let res = try await sendApp(method: "POST", path: "/v1.0/app/cfmotoserverapp/bindCar_v3", query: [:], body: body, token: token, userId: userId)
        try requireOK(res, fallback: "绑定车辆失败")
    }

    func unbindVehicle(vin: String, token: String, userId: String?) async throws {
        let res = try await sendApp(method: "DELETE", path: "/v1.0/app/cfmotoserverapp/carSet/\(vin)", query: [:], body: nil, token: token, userId: userId)
        try requireOK(res, fallback: "解绑车辆失败")
    }

    func saveVehicleAliasAndPlate(vin: String, name: String, plateNo: String, token: String, userId: String?) async throws {
        let body: [String: Any] = [
            "vinNo": vin,
            "vehicleName": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "licensePlate": plateNo.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        let res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/carSet", query: [:], body: body, token: token, userId: userId)
        try requireOK(res, fallback: "保存车辆名称/车牌失败")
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
        let body: [String: Any] = [
            "vinNo": vin,
            "sharePhone": sharePhone.trimmingCharacters(in: .whitespacesAndNewlines),
            "shareName": remarkName.trimmingCharacters(in: .whitespacesAndNewlines),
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
            let id = JSONValue.string(row["id"] ?? row["cardId"] ?? row["cardNo"]) ?? "nfc-\(idx)"
            let name = JSONValue.string(row["cardName"] ?? row["name"]) ?? "NFC 卡片 \(idx + 1)"
            let no = JSONValue.string(row["cardNo"] ?? row["serialNo"]) ?? id
            let st = JSONValue.string(row["status"] ?? row["state"]) == "0" ? "已停用" : "正常可用"
            return NfcCardItem(id: id, name: name, cardNo: no, statusText: st)
        }
    }

    func renameNfcCard(vin: String, cardId: String, newName: String, token: String, userId: String?) async throws {
        let body: [String: Any] = ["vinNo": vin, "id": cardId, "cardName": newName]
        let res = try await sendApp(method: "POST", path: "/v1.0/app/cfmotoserverapp/vehicleSet/nfc/rename", query: [:], body: body, token: token, userId: userId)
        try requireOK(res, fallback: "重命名 NFC 卡失败")
    }

    // MARK: - 3. 4G 远程控车（AES-256-ECB + 明文双兜底）

    enum RemoteControlAction: String, Identifiable {
        case unlock = "远程开锁"
        case lock = "远程关锁"
        case openSeat = "打开坐垫"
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
                DiagnosticsStore.log("CTRL", "4G 控车回执超时（车机通常已执行）：\(msg)", level: .warn)
                return "指令已下发（4G 唤醒较慢，请稍后下拉刷新确认）"
            }
            DiagnosticsStore.log("CTRL", "4G 控车失败：\(err.localizedDescription)", level: .error)
            throw err
        }
    }

    private func performRemoteControl(vin: String, action: RemoteControlAction, token: String, userId: String?) async throws -> String {
        switch action {
        case .unlock, .lock:
            let lockFlag = (action == .unlock) ? 1 : 0
            let key = gatewayConfig.vehicleAesKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if gatewayConfig.useEncryptedUnlock, key.count == 32,
               let cipher = GatewaySigner.aesECBEncryptBase64(
                   plainText: "{\n  \"lockFlag\" : \"\(lockFlag)\",\n  \"vinNo\" : \"\(vin)\"\n}",
                   keyASCII: key
               ) {
                let plain = "{\n  \"lockFlag\" : \"\(lockFlag)\",\n  \"vinNo\" : \"\(vin)\"\n}"
                let res = try await sendAppRawBody(
                    method: "POST",
                    path: "/v1.0/app/cfmotoserverapp/vehicleSet/network/unlock",
                    signBody: plain,
                    httpBody: "{\"secret\":\"\(cipher)\"}",
                    token: token,
                    userId: userId,
                    timeout: 25
                )
                let code = Self.codeString(res["code"])
                if code.isEmpty || code == "10000" || code == "0" {
                    let msg = action == .unlock ? "云端开锁指令已下发" : "云端关锁指令已下发"
                    DiagnosticsStore.log("CTRL", "\(msg) (VIN=\(vin.suffix(6)))", level: .ok)
                    return msg
                }
                let fallbackRes = try await sendApp(
                    method: "POST",
                    path: "/v1.0/app/cfmotoserverapp/vehicleSet/network/unlock",
                    query: [:],
                    body: ["vinNo": vin, "lockFlag": lockFlag],
                    token: token,
                    userId: userId,
                    timeout: 25
                )
                try requireOK(fallbackRes, fallback: "\(action.rawValue)失败")
            } else {
                let res = try await sendApp(
                    method: "POST",
                    path: "/v1.0/app/cfmotoserverapp/vehicleSet/network/unlock",
                    query: [:],
                    body: ["vinNo": vin, "lockFlag": lockFlag],
                    token: token,
                    userId: userId,
                    timeout: 25
                )
                try requireOK(res, fallback: "\(action.rawValue)失败")
            }
            return action == .unlock ? "云端开锁指令已下发" : "云端关锁指令已下发"

        case .openSeat:
            let res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyTwo/one",
                query: [:],
                body: ["commond": "28", "commondParam": "1", "vcu": vin, "version": "v2"],
                token: token,
                userId: userId,
                timeout: 25
            )
            try requireOK(res, fallback: "开坐垫失败")
            return "坐垫解锁指令已下发"

        case .findFlash:
            let res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleInfo/control/\(vin)",
                query: [:],
                body: nil,
                token: token,
                userId: userId,
                timeout: 25
            )
            let code = Self.codeString(res["code"])
            if !(code.isEmpty || code == "10000" || code == "0") {
                let retryRes = try await sendApp(
                    method: "PUT",
                    path: "/v1.0/app/cfmotoserverapp/vehicleInfo/control/\(vin)",
                    query: [:],
                    body: [:],
                    token: token,
                    userId: userId,
                    timeout: 25
                )
                try requireOK(retryRes, fallback: "闪灯寻车失败")
            }
            return "闪灯寻车指令已下发"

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
            return "鸣笛寻车指令已下发"
        }
    }

    // MARK: - 4. 车辆设置、自定义驾驶模式 M1/M2、感应解锁 3.0 云端配置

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

    func updateVehicleSetting(vin: String, item: VehicleSettingItem, value: String, token: String, userId: String?) async throws {
        let res: [String: Any]
        switch item.endpoint {
        case .soundSize:
            let size = min(100, max(0, Int(value) ?? 0))
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/soundSize", query: [:], body: ["size": size, "vcu": vin], token: token, userId: userId)
        case .lowPower:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/lowPowerRule/one", query: [:], body: ["ruleId": "", "value": value, "vcu": vin], token: token, userId: userId)
        case .lowPowerPhone:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/lowPowerPhoneReminder", query: [:], body: ["open": value == "1" ? 1 : 0, "vinNo": vin], token: token, userId: userId)
        case .motoPlay:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/motoPlay/one", query: [:], body: ["vinNo": vin, "motoPlay": value == "1" ? 1 : 0], token: token, userId: userId)
        case .chargePower:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/chargePower", query: [:], body: ["power": value, "vinNo": vin], token: token, userId: userId)
        case .propertyTwo:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyTwo/one", query: [:], body: ["commond": item.cmd, "commondParam": value, "vcu": vin, "version": item.version], token: token, userId: userId)
        case .property:
            res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyOne/one",
                query: [:],
                body: ["commond": item.cmd, "commondParam": value, "relatedFunctions": NSNull(), "vcu": vin, "version": item.version],
                token: token,
                userId: userId
            )
        }
        try requireOK(res, fallback: "\(item.title)下发失败")
        DiagnosticsStore.log("SET", "更新车辆设置 \(item.title)=\(value)", level: .ok)
    }

    func fetchCustomDrivingModes(vin: String, token: String, userId: String?) async -> [CustomDrivingModeProfile] {
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/app/custom/driving/mode",
            query: ["vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ) else {
            return [.defaultM1, .defaultM2]
        }
        let rows = Self.unwrapRowArray(res["data"])
        guard !rows.isEmpty else { return [.defaultM1, .defaultM2] }
        return rows.enumerated().map { idx, row in
            let modeId = JSONValue.int(row["modeType"] ?? row["id"]) ?? (idx + 1)
            let name = JSONValue.string(row["modeName"] ?? row["name"]) ?? "M\(modeId) 自定义模式"
            let enabled = JSONValue.bool(row["enableStatus"] ?? row["openStatus"] ?? row["enabled"]) ?? (modeId == 1)
            let speed = JSONValue.int(row["limitSpeed"] ?? row["maxSpeed"]) ?? 65
            let throttle = JSONValue.int(row["throttleSensitivity"] ?? row["throttle"]) ?? 2
            let regen = JSONValue.int(row["energyRecovery"] ?? row["kineticRecovery"]) ?? 1
            let torque = JSONValue.int(row["outputTorque"] ?? row["torque"]) ?? 85
            return CustomDrivingModeProfile(
                id: modeId,
                name: name,
                enabled: enabled,
                maxSpeedKph: max(25, min(120, speed)),
                throttleResponse: max(1, min(3, throttle)),
                energyRecovery: max(0, min(2, regen)),
                torquePercent: max(40, min(100, torque))
            )
        }
    }

    func saveCustomDrivingMode(vin: String, profile: CustomDrivingModeProfile, token: String, userId: String?) async throws {
        _ = try? await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/custom/driving/mode/enable",
            query: [:],
            body: ["vinNo": vin, "modeType": profile.id, "enableStatus": profile.enabled ? 1 : 0],
            token: token,
            userId: userId
        )
        let body: [String: Any] = [
            "vinNo": vin,
            "modeType": profile.id,
            "modeName": profile.name,
            "enableStatus": profile.enabled ? 1 : 0,
            "limitSpeed": profile.maxSpeedKph,
            "throttleSensitivity": profile.throttleResponse,
            "energyRecovery": profile.energyRecovery,
            "outputTorque": profile.torquePercent,
        ]
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/custom/driving/mode/setting",
            query: [:],
            body: body,
            token: token,
            userId: userId
        )
        try requireOK(res, fallback: "保存 \(profile.name) 失败")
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
        let dottedDay = Self.formatDate(Date(), "yyyy.MM.dd")
        let dottedMonth = Self.formatDate(monthDate, "yyyy.MM")

        let homeTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/homeRideInfo", query: ["vinNo": vin], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let dayTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/rideDayInfo", query: ["date": dottedDay, "vinNo": vin], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let monthDaysTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/rideMonthInfo", query: ["month": dottedMonth, "vinNo": vin], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let monthTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/myRideInfo", query: ["month": dottedMonth, "vinNo": vin], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }

        let homeRes = (await homeTask.value).value
        let dayRes = (await dayTask.value).value
        let monthDaysRes = (await monthDaysTask.value).value
        let monthRes = (await monthTask.value).value

        if let home = Self.unwrapDict(homeRes?["data"]) {
            stats.todayMileageKm = JSONValue.double(home["rideMileageDay"]) ?? 0
            stats.todayMinutes = JSONValue.int(home["ridingTimeDayUnitMinute"] ?? home["ridingTimeUnitMinute"]) ?? 0
            stats.lastMileageKm = JSONValue.double(home["lastRideMileage"]) ?? 0
            stats.lastMinutes = JSONValue.int(home["lastRidingTimeUnitMinute"]) ?? 0
            stats.todayMaxSpeedKph = JSONValue.double(home["maxSpeed"] ?? home["maxSpeedDay"]) ?? 0
        }
        if let day = Self.unwrapDict(dayRes?["data"]) {
            if let km = JSONValue.double(day["rideMileageDay"] ?? day["rideMileage"]), km > 0 { stats.todayMileageKm = km }
            if let mins = JSONValue.int(day["ridingTimeDayUnitMinute"] ?? day["ridingTimeUnitMinute"]), mins > 0 { stats.todayMinutes = mins }
            if let spd = JSONValue.double(day["maxSpeed"] ?? day["maxSpeedDay"]), spd > 0 { stats.todayMaxSpeedKph = spd }
            stats.accelTimes = JSONValue.int(day["accelerationTimesDay"] ?? day["accelerationTimes"]) ?? stats.accelTimes
            stats.brakeTimes = JSONValue.int(day["brakesTimesDay"] ?? day["brakesTimes"]) ?? stats.brakeTimes
            stats.bendTimes = JSONValue.int(day["bendingTimesDay"] ?? day["bendingTimes"]) ?? stats.bendTimes
        }

        let dayRows = Self.unwrapRowArray(monthDaysRes?["data"])
        if !dayRows.isEmpty {
            var kmSum = 0.0
            var minSum = 0
            var days = Set<String>()
            for row in dayRows {
                let km = JSONValue.double(row["rideMileage"] ?? row["rideMileageDay"] ?? row["mileage"]) ?? 0
                let mins = JSONValue.int(row["ridingTimeUnitMinute"] ?? row["ridingTimeDayUnitMinute"]) ?? 0
                let dt = JSONValue.string(row["date"] ?? row["dayTime"] ?? row["rideDate"]) ?? ""
                kmSum += km
                minSum += mins
                if !dt.isEmpty && (km > 0 || mins > 0) { days.insert(dt) }
            }
            if kmSum > 0 { stats.monthMileageKm = kmSum }
            if minSum > 0 { stats.monthMinutes = minSum }
            if !days.isEmpty { stats.monthRideDays = days.count }
        }

        if let month = monthRes?["data"] as? [String: Any] {
            if let km = JSONValue.double(month["rideMileageMonth"] ?? month["rideMileage"] ?? month["totalMileage"]), km > stats.monthMileageKm {
                stats.monthMileageKm = km
            }
            if let mins = JSONValue.int(month["ridingTimeMonthUnitMinute"] ?? month["ridingTimeUnitMinute"]), mins > stats.monthMinutes {
                stats.monthMinutes = mins
            }
            if let d = JSONValue.int(month["rideDays"] ?? month["ridingDays"]), d > stats.monthRideDays {
                stats.monthRideDays = d
            }
            stats.monthMaxSpeedKph = JSONValue.double(month["maxSpeedMonth"] ?? month["maxSpeed"]) ?? stats.monthMaxSpeedKph
        }
        return stats
    }

    func fetchRideTracks(vin: String, monthDate: Date = Date(), pageSize: Int = 50, token: String, userId: String?) async throws -> [RideTrack] {
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month], from: monthDate)
        comps.day = 1
        let start = cal.date(from: comps) ?? monthDate
        let nextMonth = cal.date(byAdding: .month, value: 1, to: start) ?? monthDate
        let monthEnd = cal.date(byAdding: .day, value: -1, to: nextMonth) ?? monthDate
        let end = min(monthEnd, Date())
        let year = cal.component(.year, from: start)

        let startDateStr = Self.formatDate(start, "yyyy-MM-dd")
        let endDateStr = Self.formatDate(end, "yyyy-MM-dd")
        let startMonthStr = Self.formatDate(start, "yyyy-MM")
        let endMonthStr = Self.formatDate(end, "yyyy-MM")

        var all: [RideTrack] = []
        var seen = Set<String>()
        let batchSize = 5
        let maxPages = 35
        var pageStart = 1

        outerLoop: while pageStart <= maxPages {
            let pageEnd = min(pageStart + batchSize - 1, maxPages)
            let pageTasks: [(Int, Task<[RideTrack], Never>)] = (pageStart...pageEnd).map { page in
                let query: [String: String] = [
                    "endDateTime": endDateStr,
                    "endTime": endMonthStr,
                    "page": "\(page)",
                    "pageSize": "\(pageSize)",
                    "startDateTime": startDateStr,
                    "startTime": startMonthStr,
                    "vinNo": vin,
                ]
                let task = Task<[RideTrack], Never> {
                    guard let res = try? await self.sendApp(
                        method: "GET",
                        path: "/v1.0/app/cfmotoserverapp/ridetrack_v2",
                        query: query,
                        body: nil,
                        token: token,
                        userId: userId
                    ) else {
                        return []
                    }
                    let code = Self.codeString(res["code"])
                    guard code.isEmpty || code == "10000" else { return [] }
                    return Self.parseRideTracks(res["data"], defaultYear: year)
                }
                return (page, task)
            }
            var batchResults: [(Int, [RideTrack])] = []
            for (page, task) in pageTasks {
                let tracks = await task.value
                batchResults.append((page, tracks))
            }

            for (_, batch) in batchResults {
                if batch.isEmpty { break outerLoop }
                var added = 0
                for track in batch where seen.insert(track.id).inserted {
                    all.append(track)
                    added += 1
                }
                if added == 0 { break outerLoop }
            }
            pageStart += batchSize
        }

        return all.sorted {
            if $0.dayKey != $1.dayKey { return $0.dayKey > $1.dayKey }
            return $0.startTimeText > $1.startTimeText
        }
    }

    // MARK: - 6. 消息通知、OTA、每日签到、盲盒与积分

    func fetchMessages(token: String, userId: String) async -> [MessageItem] {
        guard !userId.isEmpty,
              let res = try? await sendApp(
                  method: "GET",
                  path: "/v1.0/mine/cfmotoservermine/app/Message/list_v2",
                  query: ["messageKind": "3", "page": "1", "pageSize": "30", "userId": userId],
                  body: nil,
                  token: token,
                  userId: userId
              ) else { return [] }
        return Self.unwrapRowArray(res["data"]).enumerated().map { idx, row in
            let id = JSONValue.string(row["messageId"] ?? row["id"]) ?? "msg-\(idx)"
            let title = JSONValue.string(row["title"] ?? row["messageTitle"]) ?? "车辆消息"
            let content = JSONValue.string(row["content"] ?? row["messageContent"] ?? row["describe"]) ?? ""
            let time = JSONValue.string(row["createTime"] ?? row["sendTime"]) ?? ""
            let read = JSONValue.int(row["readStatus"] ?? row["isRead"]) == 1
            let cat = JSONValue.string(row["typeName"] ?? row["category"]) ?? "车况提醒"
            return MessageItem(id: id, title: title, content: content, timeText: time, isRead: read, category: cat)
        }
    }

    func markAllMessagesRead(token: String, userId: String?) async {
        _ = try? await sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/app/Message/read", query: ["messageKind": "3"], body: nil, token: token, userId: userId)
    }

    func fetchOtaInfo(vin: String, token: String, userId: String?) async -> OtaVersionInfo {
        var info = OtaVersionInfo()
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/ota/mmi/info/v2",
            query: ["vinNo": vin],
            body: nil,
            token: token,
            userId: userId
        ), let data = Self.unwrapDict(res["data"]) else {
            return info
        }
        info.currentVersion = JSONValue.string(data["currentVersion"] ?? data["mmiVersion"] ?? data["version"]) ?? "最新固件"
        info.targetVersion = JSONValue.string(data["targetVersion"] ?? data["newVersion"])
        info.releaseNotes = JSONValue.string(data["upgradeDesc"] ?? data["content"] ?? data["remark"]) ?? "当前车机固件处于稳定状态。"
        info.hasUpdate = JSONValue.bool(data["needUpgrade"] ?? data["hasNewVersion"]) ?? (info.targetVersion != nil && info.targetVersion != info.currentVersion)
        info.updatedAtText = JSONValue.string(data["updateTime"] ?? data["publishTime"]) ?? ""
        return info
    }

    func fetchPointsDashboard(token: String, userId: String?) async -> PointsDashboard {
        var board = PointsDashboard()
        let today = SignInStatusInfo.todayString()
        let month = SignInStatusInfo.currentMonthString()

        let calendarTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendH5(method: "GET", path: "/cfmotoservermine/H5/signin/info", query: ["server_name": "SMART", "month": month], token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let statusTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendH5(method: "GET", path: "/cfmotoservermine/H5/signin", query: ["server_name": "SMART"], token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let countTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/signin/count", query: [:], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let totalTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/integral/totalIntegral", query: [:], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let detailTask = Task<SendableJSONBox, Never> {
            do {
                return SendableJSONBox(value: try await self.sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/integral/detail", query: ["page": "1", "pageSize": "30"], body: nil, token: token, userId: userId))
            } catch {
                return SendableJSONBox(value: nil)
            }
        }

        let calRes = (await calendarTask.value).value
        let statusRes = (await statusTask.value).value
        let countRes = (await countTask.value).value
        let totalRes = (await totalTask.value).value
        let detailRes = (await detailTask.value).value

        var signIn = SignInStatusInfo()
        if let calData = Self.unwrapDict(calRes?["data"]) {
            signIn.signCount = JSONValue.int(calData["signCount"]) ?? 0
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
        if let stData = Self.unwrapDict(statusRes?["data"]) {
            if let cont = JSONValue.int(stData["continueDays"]), cont > 0 { signIn.continueDays = cont }
            if let cnt = JSONValue.int(stData["signCount"]), cnt > 0 { signIn.signCount = cnt }
            signIn.signPrizeDate = JSONValue.string(stData["signPrizeDate"]) ?? signIn.signPrizeDate
            signIn.lastTime = JSONValue.string(stData["lastTime"])
            if let last = signIn.lastTime, last.hasPrefix(today) { signIn.signedToday = true }
        }
        if let cntData = Self.unwrapDict(countRes?["data"]) {
            signIn.totalSignCount = JSONValue.int(cntData["count"])
            if JSONValue.string(cntData["signStatus"]) == "1" { signIn.signedToday = true }
        }
        board.signIn = signIn

        if let totalVal = totalRes?["data"] {
            if let num = JSONValue.int(totalVal) {
                board.totalPoints = num
            } else if let map = totalVal as? [String: Any] {
                board.totalPoints = JSONValue.int(map["integralTotal"] ?? map["availableIntegralTotal"] ?? map["totalIntegral"] ?? map["total"]) ?? 0
            }
        }

        let detailRows = Self.unwrapRowArray(detailRes?["data"])
        board.records = detailRows.enumerated().map { idx, row in
            let title = JSONValue.string(row["ruleName"] ?? row["remark"] ?? row["name"] ?? row["sourceName"] ?? row["desc"]) ?? "积分变动"
            let score = JSONValue.int(row["integralNumber"] ?? row["integral"] ?? row["score"] ?? row["changeIntegral"]) ?? 0
            let time = JSONValue.string(row["createDate"] ?? row["createTime"] ?? row["time"]) ?? ""
            let id = JSONValue.string(row["id"]) ?? "pt-\(idx)-\(time)"
            return PointsRecord(id: id, title: title, delta: score, timeText: time)
        }
        return board
    }

    func performDailySignIn(token: String, userId: String?) async throws -> (message: String, alreadySigned: Bool) {
        let res = try await sendH5(method: "POST", path: "/cfmotoservermine/H5/signin", query: ["server_name": "SMART"], body: [:], token: token, userId: userId)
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

    func openSignInBlindBox(token: String, userId: String?) async throws -> (message: String, claimed: Bool) {
        let res = try await sendH5(method: "GET", path: "/cfmotoservermine/H5/signin/lottery", query: ["server_name": "SMART", "boxType": "0"], token: token, userId: userId)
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

    // MARK: - 底层签名与 HTTP 传输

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
        let (url, queryString) = try Self.buildURL(host: Self.appHost, path: path, query: query)
        var bodyString = ""
        if (method == "POST" || method == "PUT"), let body {
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            bodyString = String(data: data, encoding: .utf8) ?? "{}"
        }
        return try await executeAppRequest(
            url: url,
            method: method,
            queryString: queryString,
            signBody: bodyString,
            httpBody: (method == "POST" || method == "PUT") ? bodyString : nil,
            token: token,
            userId: userId,
            isLogin: isLogin,
            skipAuth: skipAuth,
            timeout: timeout
        )
    }

    private func sendAppRawBody(
        method: String,
        path: String,
        signBody: String,
        httpBody: String,
        token: String?,
        userId: String?,
        timeout: TimeInterval = 25
    ) async throws -> [String: Any] {
        let (url, queryString) = try Self.buildURL(host: Self.appHost, path: path, query: [:])
        return try await executeAppRequest(
            url: url,
            method: method,
            queryString: queryString,
            signBody: signBody,
            httpBody: httpBody,
            token: token,
            userId: userId,
            isLogin: false,
            skipAuth: false,
            timeout: timeout
        )
    }

    private func executeAppRequest(
        url: URL,
        method: String,
        queryString: String,
        signBody: String,
        httpBody: String?,
        token: String?,
        userId: String?,
        isLogin: Bool,
        skipAuth: Bool,
        timeout: TimeInterval
    ) async throws -> [String: Any] {
        let cfg = gatewayConfig
        let signed = GatewaySigner.signApp(query: queryString, bodyJSON: signBody, config: cfg)
        let ua = GatewaySigner.randomOfficialUA()

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "interfaceversion")
        request.setValue(signed.sign, forHTTPHeaderField: "Cfmoto-X-Sign")
        request.setValue(signed.param, forHTTPHeaderField: "Cfmoto-X-Param")
        request.setValue("0", forHTTPHeaderField: "Cfmoto-X-Sign-Type")
        request.setValue(signed.sign, forHTTPHeaderField: "signature")
        request.setValue(signed.appId, forHTTPHeaderField: "appid")
        request.setValue(signed.timestamp, forHTTPHeaderField: "timestamp")
        request.setValue(signed.nonce, forHTTPHeaderField: "nonce")
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        request.setValue(ua, forHTTPHeaderField: "x-app-info")

        if isLogin {
            let cleanBasic = cfg.basicAuth.replacingOccurrences(of: #"^Basic\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            request.setValue("Basic \(cleanBasic)", forHTTPHeaderField: "Authorization")
        } else if !skipAuth {
            if let token, !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            if let userId, !userId.isEmpty {
                request.setValue(userId, forHTTPHeaderField: "user_id")
                request.setValue("user_id=\(userId)", forHTTPHeaderField: "Cookie")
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
        token: String?,
        userId: String?
    ) async throws -> [String: Any] {
        let (url, queryString) = try Self.buildURL(host: Self.h5Host, path: path, query: query)
        let signed = GatewaySigner.signH5(query: queryString, config: gatewayConfig)
        let ua = GatewaySigner.randomOfficialUA()

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 18
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh-Hans;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue(signed.sign, forHTTPHeaderField: "Cfmoto-X-Sign")
        request.setValue(signed.param, forHTTPHeaderField: "Cfmoto-X-Param")
        request.setValue("0", forHTTPHeaderField: "Cfmoto-X-Sign-Type")
        request.setValue(signed.sign, forHTTPHeaderField: "signature")
        request.setValue(signed.appId, forHTTPHeaderField: "appid")
        request.setValue(signed.timestamp, forHTTPHeaderField: "timestamp")
        request.setValue(signed.nonce, forHTTPHeaderField: "nonce")
        request.setValue(ua, forHTTPHeaderField: "x-app-info")
        if let token, !token.isEmpty {
            request.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let userId, !userId.isEmpty {
            request.setValue(userId, forHTTPHeaderField: "user_id")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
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

    private static func buildURL(host: String, path: String, query: [String: String]) throws -> (URL, String) {
        guard var components = URLComponents(string: host + path) else {
            throw ZeehoAPIError.network("无效接口地址：\(path)")
        }
        guard !query.isEmpty else {
            guard let url = components.url else { throw ZeehoAPIError.network("无效接口地址") }
            return (url, "")
        }
        let sortedQuery = query.keys.sorted().compactMap { key -> String? in
            let val = query[key] ?? ""
            guard !val.isEmpty else { return nil }
            let encoded = val.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? val
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        components.percentEncodedQuery = sortedQuery
        guard let url = components.url else { throw ZeehoAPIError.network("无效接口地址") }
        return (url, sortedQuery)
    }

    private func requireOK(_ response: [String: Any], fallback: String) throws {
        let code = Self.codeString(response["code"])
        if code.isEmpty || code == "10000" || code == "0" { return }
        throw ZeehoAPIError.server(code: code, message: Self.errorText(response) ?? fallback)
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
            return (dict["list"] as? [[String: Any]])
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

    static func formatDate(_ date: Date, _ fmt: String) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = fmt
        return df.string(from: date)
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
