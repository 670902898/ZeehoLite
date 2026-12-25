import Foundation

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
            return "登录凭据已过期，请重新登录或导入新 Token"
        }
    }
}

/// 极核官方云端 API 客户端（支持 App 网关 + H5 签到网关 + 手机号验证码登录 + 手动 Token 导入）
final class ZeehoAPIClient {
    static let shared = ZeehoAPIClient()

    static let appHost = "https://tapi.zeehoev.com"
    static let h5Host = "https://h5.zeehoev.com"

    private let session: URLSession
    private let store: KeychainStore

    init(store: KeychainStore = .shared) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 18
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
        self.store = store
    }

    var config: GatewayConfig {
        get { store.loadGatewayConfig() }
        set { store.saveGatewayConfig(newValue) }
    }

    var token: String? {
        get { store.string(for: .accessToken) }
        set { store.set(newValue, for: .accessToken) }
    }

    var userId: String? {
        get { store.string(for: .userId) }
        set { store.set(newValue, for: .userId) }
    }

    var phone: String? {
        get { store.string(for: .phone) }
        set { store.set(newValue, for: .phone) }
    }

    var isLoggedIn: Bool {
        !(token ?? "").isEmpty
    }

    func clearSession() {
        token = nil
        userId = nil
        phone = nil
    }

    // MARK: - 1. 双模式登录（短信验证码 & 手动导入 Token）

    func requestSMSCode(phone: String) async throws {
        let clean = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 11, clean.allSatisfy(\.isNumber) else {
            throw ZeehoAPIError.decoding("请输入 11 位中国大陆手机号")
        }
        DiagnosticsStore.log("NET", "请求短信验证码：\(clean.prefix(3))****\(clean.suffix(4))")
        let res = try await sendApp(
            method: "GET",
            path: "/v1.0/mine/cfmotoservermine/authCode/\(clean)",
            query: [:],
            body: nil,
            isLogin: false,
            skipAuth: true
        )
        try requireOK(res, fallback: "验证码发送失败")
        DiagnosticsStore.log("NET", "短信验证码已发送", level: .ok)
    }

    func loginBySMS(phone: String, code: String) async throws -> (token: String, userId: String?) {
        let cleanPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanPhone.count == 11 else { throw ZeehoAPIError.decoding("手机号格式有误") }
        guard !cleanCode.isEmpty else { throw ZeehoAPIError.decoding("请输入短信验证码") }

        let body: [String: Any] = [
            "authCode": cleanCode,
            "phone": cleanPhone,
            "city": "330100",
            "latitude": "30.274100",
            "longitude": "120.155100",
            "province": "",
            "referralCode": ""
        ]
        DiagnosticsStore.log("NET", "提交短信验证码登录…")
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/mine/cfmotoservermine/user/loginByPhone",
            query: [:],
            body: body,
            isLogin: true
        )
        try requireOK(res, fallback: "登录失败")
        guard let extractedToken = Self.extractToken(from: res["data"]) else {
            throw ZeehoAPIError.decoding("登录成功但响应缺少 access_token")
        }
        let extractedUID = Self.extractUserId(from: res["data"])
        self.token = extractedToken
        self.phone = cleanPhone
        if let extractedUID, !extractedUID.isEmpty {
            self.userId = extractedUID
        } else {
            await probeUserIdIfNeeded()
        }
        DiagnosticsStore.log("NET", "短信登录成功，uid=\(self.userId ?? "待探测")", level: .ok)
        return (extractedToken, self.userId)
    }

    /// 手动导入 Token（支持裸 Token、`Bearer xxx` 或含 access_token/userId 的 JSON 片段）
    func importToken(rawInput: String, manualUserId: String? = nil) async throws -> [Vehicle] {
        var parsedToken = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsedUid = manualUserId?.trimmingCharacters(in: .whitespacesAndNewlines)

        if parsedToken.hasPrefix("{"),
           let data = parsedToken.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let t = Self.extractToken(from: json) { parsedToken = t }
            if (parsedUid ?? "").isEmpty, let u = Self.extractUserId(from: json) { parsedUid = u }
        }

        parsedToken = parsedToken
            .replacingOccurrences(of: #"^Authorization\s*:\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"^Bearer\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard parsedToken.count >= 8 else {
            throw ZeehoAPIError.decoding("Token 长度异常，请确认已复制完整字符串")
        }

        let prevToken = self.token
        let prevUid = self.userId
        self.token = parsedToken
        if let parsedUid, !parsedUid.isEmpty { self.userId = parsedUid }

        do {
            let vehicles = try await fetchVehicles()
            await probeUserIdIfNeeded()
            DiagnosticsStore.log("NET", "Token 导入校验通过，绑定车辆 \(vehicles.count) 台", level: .ok)
            return vehicles
        } catch {
            self.token = prevToken
            self.userId = prevUid
            throw error
        }
    }

    /// 自动探测内部 userId（按 myLikeInfo → myfavoriteInfo → myActivityInfo 顺序）
    func probeUserIdIfNeeded() async {
        guard isLoggedIn, (userId ?? "").isEmpty else { return }
        let probes = [
            "/v1.0/mine/cfmotoservermine/mine/myLikeInfo",
            "/v1.0/mine/cfmotoservermine/mine/myfavoriteInfo",
            "/v1.0/mine/cfmotoservermine/mine/myActivityInfo"
        ]
        for path in probes {
            if let res = try? await sendApp(method: "GET", path: path, query: [:], body: nil),
               let uid = Self.extractUserId(from: res["data"]), !uid.isEmpty {
                self.userId = uid
                DiagnosticsStore.log("NET", "自动探测到 userId=\(uid)", level: .ok)
                return
            }
        }
    }

    // MARK: - 2. 车辆列表、车况、电池、胎压

    func fetchVehicles() async throws -> [Vehicle] {
        let res = try await sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/vehicle/list", query: [:], body: nil)
        try requireOK(res, fallback: "读取车辆列表失败")
        if (userId ?? "").isEmpty, let uid = Self.extractUserId(from: res["data"]) {
            userId = uid
        }
        return Vehicle.list(from: res)
    }

    func fetchVehicleDetail(vin: String) async throws -> Vehicle? {
        async let v1Task = try? sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/vehicleHomePage/\(vin)", query: [:], body: nil)
        async let v2Task = try? sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/vehicleHomePageV2/\(vin)", query: [:], body: nil)
        let (v1Res, v2Res) = await (v1Task, v2Task)

        var mergedJSON: [String: Any] = ["vinNo": vin]
        if let v1Data = Self.unwrapDict(v1Res?["data"]) {
            mergedJSON.merge(v1Data) { _, new in new }
            if let info = v1Data["vehicleInfo"] as? [String: Any] {
                mergedJSON.merge(info) { cur, _ in cur }
            }
        }
        if let v2Data = Self.unwrapDict(v2Res?["data"]) {
            // 仅用 v2 的非空有效值覆盖，避免 null 冲掉 v1 里的 encryptInfo / address
            for (k, v) in v2Data where !(v is NSNull) {
                if let str = v as? String, str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                mergedJSON[k] = v
            }
        }
        let parsed = Vehicle(json: mergedJSON)
        if let p = parsed {
            DiagnosticsStore.log("NET", "vehicleHomePage 解析完成：SOC=\(p.soc)% 续航=\(p.rangeKm)km encryptInfo=\(p.bleEncryptValue != nil ? "有" : "无")")
        }
        return parsed
    }

    func fetchBatteryInfo(vin: String) async throws -> BatteryStatus? {
        let res = try await sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/batteryInfo/\(vin)", query: [:], body: nil)
        try requireOK(res, fallback: "电池信息读取失败")
        guard let data = Self.unwrapDict(res["data"]) else { return nil }
        return BatteryStatus.parse(data)
    }

    func fetchTireStatus(vin: String, builtIn: Bool?) async -> TireStatus? {
        let sensorType = (builtIn == true) ? "INTERNAL" : "EXTERNAL"
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/app/vehicle/tire/monitoring",
            query: ["sensorType": sensorType, "vinNo": vin],
            body: nil
        ) else { return nil }
        guard let data = Self.unwrapDict(res["data"]) else { return nil }
        let parsed = TireStatus.parse(data)
        return parsed.hasAnyValue ? parsed : nil
    }

    // MARK: - 3. 4G 远程控车 & 车辆设置 & 云端蓝牙钥匙备案

    enum RemoteControlAction {
        case unlock
        case lock
        case openSeat
        case findFlash
        case findHorn
    }

    func sendRemoteControl(vin: String, action: RemoteControlAction) async throws -> String {
        do {
            return try await performRemoteControl(vin: vin, action: action)
        } catch let err as ZeehoAPIError {
            // 4G 唤醒车机偶尔超过 25 秒返回网络超时，此时车机往往已执行
            if case .network(let msg) = err,
               msg.lowercased().contains("timed out") || msg.contains("超时") {
                DiagnosticsStore.log("CTRL", "4G 控车回执超时（车机通常已执行）：\(msg)", level: .warn)
                return "指令已发出（车机唤醒较慢，请稍后刷新查看状态）"
            }
            DiagnosticsStore.log("CTRL", "4G 控车失败：\(err.localizedDescription)", level: .error)
            throw err
        }
    }

    private func performRemoteControl(vin: String, action: RemoteControlAction) async throws -> String {
        switch action {
        case .unlock, .lock:
            let lockFlag = (action == .unlock) ? 1 : 0
            let cfg = config
            let key = cfg.vehicleAesKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if cfg.useEncryptedUnlock, key.count == 32 {
                // 官方 App 3.0.1 & Z-Link 标准通道：对格式化明文做 AES-256-ECB+PKCS7，签名签明文、请求体发 {"secret":base64}
                let plain = "{\n  \"lockFlag\" : \"\(lockFlag)\",\n  \"vinNo\" : \"\(vin)\"\n}"
                guard let cipher = GatewaySigner.aesECBEncryptBase64(plainText: plain, keyASCII: key) else {
                    throw ZeehoAPIError.missingConfig("AES 密钥格式无效（需 32 位字符）")
                }
                let res = try await sendAppRawBody(
                    method: "POST",
                    path: "/v1.0/app/cfmotoserverapp/vehicleSet/network/unlock",
                    signBody: plain,
                    httpBody: "{\"secret\":\"\(cipher)\"}",
                    timeout: 25
                )
                let code = Self.codeString(res["code"])
                DiagnosticsStore.log("CTRL", "network/unlock(AES) code=\(code) msg=\(Self.errorText(res) ?? "ok")")
                if code.isEmpty || code == "10000" || code == "0" {
                    let msg = action == .unlock ? "云端开锁指令已下发" : "云端关锁指令已下发"
                    DiagnosticsStore.log("CTRL", "\(msg) (VIN=\(vin.suffix(6)))", level: .ok)
                    return msg
                }
                // 若非认证失效，自动回退一次明文通道兜底
                let fallbackRes = try await sendApp(
                    method: "POST",
                    path: "/v1.0/app/cfmotoserverapp/vehicleSet/network/unlock",
                    query: [:],
                    body: ["vinNo": vin, "lockFlag": lockFlag],
                    timeout: 25
                )
                let fbCode = Self.codeString(fallbackRes["code"])
                DiagnosticsStore.log("CTRL", "network/unlock(明文回退) code=\(fbCode) msg=\(Self.errorText(fallbackRes) ?? "ok")")
                try requireOK(fallbackRes, fallback: "\(action == .unlock ? "远程开锁" : "远程关锁")失败（AES:\(code) / 明文:\(fbCode)）")
            } else {
                let res = try await sendApp(
                    method: "POST",
                    path: "/v1.0/app/cfmotoserverapp/vehicleSet/network/unlock",
                    query: [:],
                    body: ["vinNo": vin, "lockFlag": lockFlag],
                    timeout: 25
                )
                DiagnosticsStore.log("CTRL", "network/unlock(明文) code=\(Self.codeString(res["code"]))")
                try requireOK(res, fallback: action == .unlock ? "远程开锁失败" : "远程关锁失败")
            }
            let msg = action == .unlock ? "云端开锁指令已下发" : "云端关锁指令已下发"
            DiagnosticsStore.log("CTRL", "\(msg) (VIN=\(vin.suffix(6)))", level: .ok)
            return msg

        case .openSeat:
            let res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyTwo/one",
                query: [:],
                body: ["commond": "28", "commondParam": "1", "vcu": vin, "version": "v2"],
                timeout: 25
            )
            DiagnosticsStore.log("CTRL", "openSeat code=\(Self.codeString(res["code"])) msg=\(Self.errorText(res) ?? "ok")")
            try requireOK(res, fallback: "开坐垫失败")
            return "坐垫解锁指令已下发"

        case .findFlash:
            let res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleInfo/control/\(vin)",
                query: [:],
                body: nil,
                timeout: 25
            )
            let code = Self.codeString(res["code"])
            DiagnosticsStore.log("CTRL", "findFlash code=\(code) msg=\(Self.errorText(res) ?? "ok")")
            if !(code.isEmpty || code == "10000" || code == "0") {
                let retryRes = try await sendApp(
                    method: "PUT",
                    path: "/v1.0/app/cfmotoserverapp/vehicleInfo/control/\(vin)",
                    query: [:],
                    body: [:],
                    timeout: 25
                )
                try requireOK(retryRes, fallback: "闪灯寻车失败（\(code)）")
            }
            return "闪灯寻车指令已下发"

        case .findHorn:
            let res = try await sendApp(
                method: "POST",
                path: "/v1.0/app/cfmotoserverapp/vehicleInfo/controlV2",
                query: [:],
                body: ["param": "4", "vin": vin],
                timeout: 25
            )
            DiagnosticsStore.log("CTRL", "findHorn code=\(Self.codeString(res["code"])) msg=\(Self.errorText(res) ?? "ok")")
            try requireOK(res, fallback: "鸣笛寻车失败")
            return "鸣笛闪灯指令已下发"
        }
    }

    func fetchVehicleSettings(vin: String) async throws -> [String: Any] {
        let res = try await sendApp(
            method: "GET",
            path: "/v1.0/app/cfmotoserverapp/vehicleSet/vehicleSetInfo/\(vin)",
            query: [:],
            body: nil
        )
        try requireOK(res, fallback: "读取车辆设置失败")
        return Self.unwrapDict(res["data"]) ?? [:]
    }

    func updateVehicleSetting(vin: String, item: VehicleSettingItem, value: String) async throws {
        let res: [String: Any]
        switch item.endpoint {
        case .soundSize:
            let size = min(100, max(0, Int(value) ?? 0))
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/soundSize", query: [:], body: ["size": size, "vcu": vin])
        case .lowPower:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/lowPowerRule/one", query: [:], body: ["ruleId": "", "value": value, "vcu": vin])
        case .motoPlay:
            res = try await sendApp(method: "PUT", path: "/v1.0/app/cfmotoserverapp/vehicleSet/motoPlay/one", query: [:], body: ["vinNo": vin, "motoPlay": value == "1" ? 1 : 0])
        case .property:
            res = try await sendApp(
                method: "PUT",
                path: "/v1.0/app/cfmotoserverapp/vehicleSet/propertyOne/one",
                query: [:],
                body: [
                    "commond": item.cmd,
                    "commondParam": value,
                    "relatedFunctions": NSNull(),
                    "vcu": vin,
                    "version": item.version
                ]
            )
        }
        try requireOK(res, fallback: "\(item.title)下发失败")
        DiagnosticsStore.log("SET", "更新车辆设置 \(item.title)=\(value)", level: .ok)
    }

    /// 蓝牙钥匙云端白名单备案（AE3 Pro 3.0 机型自动传 "3.0"）
    func registerBluetoothKeyCloud(vin: String, phoneIdentityHex: String, isGen3: Bool) async throws {
        let body: [String: Any] = [
            "vinNo": vin,
            "phoneId": phoneIdentityHex,
            "phoneName": "iPhone",
            "inductiveUnlockType": isGen3 ? "3.0" : "2.0"
        ]
        let res = try await sendApp(
            method: "POST",
            path: "/v1.0/app/cfmotoserverapp/app/inductiveUnlock/airLock/save",
            query: [:],
            body: body
        )
        try requireOK(res, fallback: "云端钥匙备案失败")
        DiagnosticsStore.log("BLE", "云端钥匙备案成功（type=\(isGen3 ? "3.0" : "2.0")）", level: .ok)
    }

    // MARK: - 4. 每日签到、盲盒与积分中心（仅合法个人接口，不含任何社区自动化发帖/点赞/转发）

    func fetchPointsDashboard() async throws -> PointsDashboard {
        await probeUserIdIfNeeded()
        var board = PointsDashboard()

        let today = SignInStatusInfo.todayString()
        let month = SignInStatusInfo.currentMonthString()

        async let calendarTask = try? sendH5(method: "GET", path: "/cfmotoservermine/H5/signin/info", query: ["server_name": "SMART", "month": month])
        async let statusTask = try? sendH5(method: "GET", path: "/cfmotoservermine/H5/signin", query: ["server_name": "SMART"])
        async let countTask = try? sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/signin/count", query: [:], body: nil)
        async let totalTask = try? sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/integral/totalIntegral", query: [:], body: nil)
        async let detailTask = try? sendApp(method: "GET", path: "/v1.0/mine/cfmotoservermine/integral/detail", query: ["page": "1", "pageSize": "30"], body: nil)
        async let tasksTask = fetchReadOnlyTaskProgress()

        let (calRes, statusRes, countRes, totalRes, detailRes, taskList) = await (
            calendarTask, statusTask, countTask, totalTask, detailTask, tasksTask
        )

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
            if let cont = JSONValue.int(stData["continueDays"]), cont > 0 {
                signIn.continueDays = cont
            }
            if let cnt = JSONValue.int(stData["signCount"]), cnt > 0 {
                signIn.signCount = cnt
            }
            signIn.signPrizeDate = JSONValue.string(stData["signPrizeDate"]) ?? signIn.signPrizeDate
            signIn.lastTime = JSONValue.string(stData["lastTime"])
            if let last = signIn.lastTime, last.hasPrefix(today) {
                signIn.signedToday = true
            }
        }
        if let cntData = Self.unwrapDict(countRes?["data"]) {
            signIn.totalSignCount = JSONValue.int(cntData["count"])
            if JSONValue.string(cntData["signStatus"]) == "1" {
                signIn.signedToday = true
            }
        }
        board.signIn = signIn

        // 解析总积分
        if let totalVal = totalRes?["data"] {
            if let num = JSONValue.int(totalVal) {
                board.totalPoints = num
            } else if let map = totalVal as? [String: Any] {
                board.totalPoints = JSONValue.int(
                    map["integralTotal"] ?? map["availableIntegralTotal"] ?? map["totalIntegral"] ?? map["total"]
                ) ?? 0
            }
        }

        // 解析积分流水
        if let rawDetail = detailRes?["data"] {
            let rows: [[String: Any]]
            if let arr = rawDetail as? [[String: Any]] {
                rows = arr
            } else if let map = rawDetail as? [String: Any] {
                rows = (map["records"] as? [[String: Any]])
                    ?? (map["list"] as? [[String: Any]])
                    ?? (map["rows"] as? [[String: Any]])
                    ?? (map["detail"] as? [[String: Any]])
                    ?? []
            } else {
                rows = []
            }
            board.records = rows.enumerated().map { idx, row in
                let title = JSONValue.string(row["ruleName"] ?? row["remark"] ?? row["name"] ?? row["sourceName"] ?? row["desc"]) ?? "积分变动"
                let score = JSONValue.int(row["integralNumber"] ?? row["integral"] ?? row["score"] ?? row["changeIntegral"]) ?? 0
                let time = JSONValue.string(row["createDate"] ?? row["createTime"] ?? row["time"]) ?? ""
                let id = JSONValue.string(row["id"]) ?? "pt-\(idx)-\(time)"
                return PointsRecord(id: id, title: title, delta: score, timeText: time)
            }
        }

        board.tasks = taskList
        return board
    }

    /// 个人每日签到（带 3 次限流退避重试）
    func performDailySignIn() async throws -> String {
        var lastMessage = "签到失败"
        for attempt in 1...3 {
            let res = try await sendH5(method: "POST", path: "/cfmotoservermine/H5/signin", query: ["server_name": "SMART"], body: [:])
            let code = Self.codeString(res["code"])
            if code == "10000" {
                DiagnosticsStore.log("SIGN", "每日签到成功", level: .ok)
                return "今日签到成功！"
            }
            lastMessage = Self.errorText(res) ?? "签到失败（\(code)）"
            if lastMessage.contains("已签") {
                return "今日已经签到过了"
            }
            if attempt < 3 && (lastMessage.contains("稍") || lastMessage.contains("频繁") || lastMessage.contains("繁忙")) {
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
                continue
            }
            break
        }
        throw ZeehoAPIError.server(code: "SIGN_FAIL", message: lastMessage)
    }

    /// 个人连签盲盒开盒（GET /H5/signin/lottery?server_name=SMART&boxType=0）
    func openSignInBlindBox() async throws -> String {
        let res = try await sendH5(
            method: "GET",
            path: "/cfmotoservermine/H5/signin/lottery",
            query: ["server_name": "SMART", "boxType": "0"]
        )
        let code = Self.codeString(res["code"])
        switch code {
        case "10000":
            let data = Self.unwrapDict(res["data"]) ?? [:]
            let vo = (data["signPrizesVO"] as? [String: Any]) ?? data
            let score = JSONValue.int(vo["integral"] ?? vo["integralScore"] ?? vo["score"]) ?? 0
            let name = JSONValue.string(vo["prizesName"] ?? vo["prizeName"]) ?? "积分奖励"
            let msg = "盲盒已开启：+\(score) 积分（\(name)）"
            DiagnosticsStore.log("SIGN", msg, level: .ok)
            return msg
        case "ALREADY_LOTTERY":
            return "今日盲盒已经开过了"
        case "NO_LOTTERY":
            return "今日暂无可开启的盲盒（连签满 30 天可开）"
        default:
            throw ZeehoAPIError.server(code: code, message: Self.errorText(res) ?? "开盲盒失败（\(code)）")
        }
    }

    /// 只读查询任务进度列表（展示已完成/未完成状态，不触发任何社区写操作）
    private func fetchReadOnlyTaskProgress() async -> [DailyTaskItem] {
        guard let uid = userId, !uid.isEmpty else { return [] }
        guard let res = try? await sendApp(
            method: "GET",
            path: "/v1.0/mine/cfmotoservermine/integral/getByUserId",
            query: ["page": "1", "pageSize": "30", "userId": uid],
            body: nil
        ) else { return [] }

        let rows: [[String: Any]]
        if let list = res["data"] as? [[String: Any]] {
            rows = list
        } else if let map = res["data"] as? [String: Any] {
            rows = (map["ps0003_01_002_VOList"] as? [[String: Any]])
                ?? (map["list"] as? [[String: Any]])
                ?? (map["records"] as? [[String: Any]])
                ?? []
        } else {
            rows = []
        }

        let hidden: Set<String> = ["1012", "1017", "1001"]
        return rows.compactMap { row in
            guard let code = JSONValue.string(row["code"]), !hidden.contains(code) else { return nil }
            let name = JSONValue.string(row["name"] ?? row["ruleName"] ?? row["title"]) ?? code
            let pts = JSONValue.string(row["integralNumber"] ?? row["integral"] ?? row["score"]) ?? ""
            let remarks = JSONValue.string(row["remarks"] ?? row["remark"] ?? row["description"]) ?? ""
            let done = JSONValue.string(row["completeFlag"]) == "0"
            return DailyTaskItem(code: code, name: name, pointsText: pts, remarks: remarks, isDone: done)
        }
    }

    // MARK: - 5. 骑行统计与轨迹

    func fetchRideSummary(vin: String, monthDate: Date = Date()) async -> RideSummaryStats {
        var stats = RideSummaryStats()
        let dottedDay = Self.formatDate(Date(), "yyyy.MM.dd")
        let dottedMonth = Self.formatDate(monthDate, "yyyy.MM")

        async let homeTask = try? sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/homeRideInfo", query: ["vinNo": vin], body: nil)
        async let dayTask = try? sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/rideDayInfo", query: ["date": dottedDay, "vinNo": vin], body: nil)
        async let monthDaysTask = try? sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/rideMonthInfo", query: ["month": dottedMonth, "vinNo": vin], body: nil)
        async let monthTask = try? sendApp(method: "GET", path: "/v1.0/app/cfmotoserverapp/myRideInfo", query: ["month": dottedMonth, "vinNo": vin], body: nil)

        let (homeRes, dayRes, monthDaysRes, monthRes) = await (homeTask, dayTask, monthDaysTask, monthTask)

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

        // 解析 rideMonthInfo 按日数组汇总整月里程与骑行天数（避免把数组只取 first 导致只剩 1 号）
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

    /// 拉取整月全部行程（ridetrack_v2 按天分组分页，第 1 页常只有 1 号，需自动向后翻页拼齐整月）
    func fetchRideTracks(vin: String, monthDate: Date = Date(), pageSize: Int = 50) async throws -> [RideTrack] {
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
        var pagesFetched = 0
        let batchSize = 5
        let maxPages = 35

        var pageStart = 1
        outerLoop: while pageStart <= maxPages {
            let pageEnd = min(pageStart + batchSize - 1, maxPages)
            let batchResults: [(Int, [RideTrack])] = await withTaskGroup(of: (Int, [RideTrack]?).self) { group in
                for page in pageStart...pageEnd {
                    group.addTask {
                        let query: [String: String] = [
                            "endDateTime": endDateStr,
                            "endTime": endMonthStr,
                            "page": "\(page)",
                            "pageSize": "\(pageSize)",
                            "startDateTime": startDateStr,
                            "startTime": startMonthStr,
                            "vinNo": vin
                        ]
                        var res: [String: Any]?
                        for attempt in 1...2 {
                            if let ok = try? await self.sendApp(
                                method: "GET",
                                path: "/v1.0/app/cfmotoserverapp/ridetrack_v2",
                                query: query,
                                body: nil
                            ) {
                                res = ok
                                break
                            }
                            if attempt == 1 {
                                try? await Task.sleep(nanoseconds: 300_000_000)
                            }
                        }
                        guard let res else {
                            return (page, nil)
                        }
                        let code = Self.codeString(res["code"])
                        guard code.isEmpty || code == "10000" else {
                            return (page, nil)
                        }
                        return (page, Self.parseRideTracks(res["data"], defaultYear: year))
                    }
                }
                var collected: [(Int, [RideTrack])] = []
                for await (p, tracks) in group {
                    if let tracks {
                        collected.append((p, tracks))
                    } else {
                        collected.append((p, []))
                    }
                }
                return collected.sorted { $0.0 < $1.0 }
            }

            for (_, batch) in batchResults {
                pagesFetched += 1
                if batch.isEmpty {
                    break outerLoop
                }
                var added = 0
                for track in batch where seen.insert(track.id).inserted {
                    all.append(track)
                    added += 1
                }
                if added == 0 {
                    break outerLoop
                }
            }
            pageStart += batchSize
        }

        let uniqueDays = Set(all.map(\.dayKey))
        DiagnosticsStore.log("RIDE", "\(startMonthStr) 整月行程拉取完成：共 \(all.count) 段 / \(uniqueDays.count) 天（分页 \(pagesFetched) 页）")
        return all.sorted {
            if $0.dayKey != $1.dayKey { return $0.dayKey > $1.dayKey }
            return $0.startTimeText > $1.startTimeText
        }
    }

    // MARK: - 底层传输

    private func sendApp(
        method: String,
        path: String,
        query: [String: String],
        body: [String: Any]?,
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
        timeout: TimeInterval = 25
    ) async throws -> [String: Any] {
        let (url, queryString) = try Self.buildURL(host: Self.appHost, path: path, query: [:])
        return try await executeAppRequest(
            url: url,
            method: method,
            queryString: queryString,
            signBody: signBody,
            httpBody: httpBody,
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
        isLogin: Bool,
        skipAuth: Bool,
        timeout: TimeInterval
    ) async throws -> [String: Any] {
        let cfg = config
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
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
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
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        let (url, queryString) = try Self.buildURL(host: Self.h5Host, path: path, query: query)
        let cfg = config
        let signed = GatewaySigner.signH5(query: queryString, config: cfg)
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
            clearSession()
            throw ZeehoAPIError.unauthorized
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let rawText = String(data: data, encoding: .utf8) ?? ""
            if rawText.lowercased().contains("invalid_token") {
                clearSession()
                throw ZeehoAPIError.unauthorized
            }
            throw ZeehoAPIError.decoding("响应解析失败（HTTP \(http.statusCode)）")
        }

        let code = Self.codeString(obj["code"])
        if code == "401" {
            clearSession()
            throw ZeehoAPIError.unauthorized
        }
        if http.statusCode >= 400 {
            throw ZeehoAPIError.server(code: code, message: Self.errorText(obj) ?? "请求失败（HTTP \(http.statusCode)）")
        }
        return obj
    }

    // MARK: - 辅助方法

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
        guard let url = components.url else {
            throw ZeehoAPIError.network("无效接口地址")
        }
        return (url, sortedQuery)
    }

    private func requireOK(_ response: [String: Any], fallback: String) throws {
        let code = Self.codeString(response["code"])
        if code.isEmpty || code == "10000" || code == "0" { return }
        throw ZeehoAPIError.server(code: code, message: Self.errorText(response) ?? fallback)
    }

    static func codeString(_ raw: Any?) -> String {
        JSONValue.string(raw) ?? ""
    }

    static func errorText(_ response: [String: Any]) -> String? {
        switch codeString(response["code"]) {
        case "30121": return "网关签名校验未通过（30121），请检查设置中的 AppId / AppSecret"
        case "40005": return "请求过于频繁或操作受限（40005）"
        case "3006CM0002001": return "手机号格式有误"
        case "3006CM0002002": return "验证码有误或已过期，请重新获取"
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

    private static func formatDate(_ date: Date, _ fmt: String) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = fmt
        return df.string(from: date)
    }

    private static func parseRideTracks(_ raw: Any?, defaultYear: Int = Calendar.current.component(.year, from: Date())) -> [RideTrack] {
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

        return rows.enumerated().compactMap { _, row -> RideTrack? in
            let points = parseTrajectory(row["trajectory"] as? String)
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
                bendTimes: JSONValue.int(row["bendingTimes"] ?? row["bendingTimesDay"] ?? row["bendTimes"]) ?? 0,
                socUsed: socUsed,
                points: points
            )
        }
    }

    /// 统一归一化日期键为 yyyy.MM.dd（兼容 yyyy-MM-dd、yyyy.MM.dd、MM.dd、时间戳）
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
