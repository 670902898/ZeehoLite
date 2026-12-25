import AVFoundation
import CoreLocation
import Foundation

/// 高德坐标转换与电动车路径规划模型
struct AmapPOI: Identifiable, Equatable {
    let id: String
    let name: String
    let address: String
    let district: String
    let latitude: Double
    let longitude: Double
    let distanceMeters: Int?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct AmapRouteStep: Identifiable, Equatable {
    let id: Int
    let instruction: String
    let roadName: String
    let action: String
    let distanceMeters: Int
    let durationSeconds: Int
    let coordinates: [CLLocationCoordinate2D]

    static func == (lhs: AmapRouteStep, rhs: AmapRouteStep) -> Bool {
        lhs.id == rhs.id && lhs.instruction == rhs.instruction && lhs.distanceMeters == rhs.distanceMeters
    }

    var turnSymbolName: String {
        if action.contains("左转") || instruction.contains("左转") { return "arrow.turn.up.left" }
        if action.contains("右转") || instruction.contains("右转") { return "arrow.turn.up.right" }
        if action.contains("左前") || instruction.contains("左前方") { return "arrow.up.left" }
        if action.contains("右前") || instruction.contains("右前方") { return "arrow.up.right" }
        if action.contains("掉头") || instruction.contains("掉头") { return "arrow.uturn.down" }
        if action.contains("到达") || instruction.contains("目的地") { return "flag.checkered" }
        return "arrow.up"
    }
}

struct AmapRoutePlan: Equatable {
    let modeTitle: String
    let destinationName: String
    let totalDistanceMeters: Int
    let totalDurationSeconds: Int
    let steps: [AmapRouteStep]
    let fullPolyline: [CLLocationCoordinate2D]

    static func == (lhs: AmapRoutePlan, rhs: AmapRoutePlan) -> Bool {
        lhs.destinationName == rhs.destinationName && lhs.totalDistanceMeters == rhs.totalDistanceMeters && lhs.steps.count == rhs.steps.count
    }

    var distanceText: String {
        if totalDistanceMeters >= 1000 {
            return String(format: "%.1f 公里", Double(totalDistanceMeters) / 1000.0)
        }
        return "\(totalDistanceMeters) 米"
    }

    var durationText: String {
        let mins = max(1, (totalDurationSeconds + 30) / 60)
        if mins >= 60 {
            return "\(mins / 60) 小时 \(mins % 60) 分"
        }
        return "\(mins) 分钟"
    }
}

/// 中国大陆 WGS-84 ↔ GCJ-02 坐标转换（消除 iOS GPS 与高德坐标约 500 米偏移）
enum ChinaCoordTransform {
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    static func wgs84ToGcj02(_ coord: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        if isOutOfChina(lat: coord.latitude, lon: coord.longitude) {
            return coord
        }
        var dLat = transformLat(x: coord.longitude - 105.0, y: coord.latitude - 35.0)
        var dLon = transformLon(x: coord.longitude - 105.0, y: coord.latitude - 35.0)
        let radLat = coord.latitude / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return CLLocationCoordinate2D(latitude: coord.latitude + dLat, longitude: coord.longitude + dLon)
    }

    private static func isOutOfChina(lat: Double, lon: Double) -> Bool {
        lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
}

/// 高德电动车导航引擎（使用用户自己的高德 Web 服务 Key，不受全能签改 Bundle ID 影响）
@MainActor
final class AmapNavigationManager: NSObject, ObservableObject {
    static let shared = AmapNavigationManager()

    enum RouteMode: String, CaseIterable, Identifiable {
        case electrobike = "电动车（推荐）"
        case bicycling = "骑行"
        case driving = "摩托车/驾车"

        var id: String { rawValue }
        var endpoint: String {
            switch self {
            case .electrobike: return "https://restapi.amap.com/v5/direction/electrobike"
            case .bicycling: return "https://restapi.amap.com/v5/direction/bicycling"
            case .driving: return "https://restapi.amap.com/v5/direction/driving"
            }
        }
    }

    @Published var amapKey: String {
        didSet { UserDefaults.standard.set(amapKey.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.keyStorage) }
    }
    @Published var routeMode: RouteMode = .electrobike
    @Published var voiceEnabled: Bool = true {
        didSet { UserDefaults.standard.set(voiceEnabled, forKey: Self.voiceStorage) }
    }

    @Published private(set) var currentGcjCoord: CLLocationCoordinate2D?
    @Published private(set) var currentSpeedKph: Double = 0
    @Published private(set) var currentHeading: Double = 0
    @Published private(set) var locationStatusText = "等待获取 GPS 定位"

    @Published private(set) var searchResults: [AmapPOI] = []
    @Published private(set) var isSearching = false
    @Published private(set) var isRouting = false
    @Published private(set) var routeError: String?

    @Published private(set) var activePlan: AmapRoutePlan?
    @Published private(set) var isNavigating = false
    @Published private(set) var activeStepIndex = 0
    @Published private(set) var distanceToNextTurnMeters: Int = 0
    @Published private(set) var remainingDistanceMeters: Int = 0

    private static let keyStorage = "zeeholite.amap.webKey.v1"
    private static let voiceStorage = "zeeholite.amap.voice.v1"

    private let locationManager = CLLocationManager()
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var lastSpokenStepIndex = -1
    private var lastRerouteAt: Date = .distantPast
    private var activeDestination: AmapPOI?

    private override init() {
        self.amapKey = UserDefaults.standard.string(forKey: Self.keyStorage) ?? ""
        self.voiceEnabled = UserDefaults.standard.object(forKey: Self.voiceStorage) as? Bool ?? true
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 3
    }

    var hasKey: Bool {
        !amapKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var currentStep: AmapRouteStep? {
        guard let plan = activePlan, activeStepIndex < plan.steps.count else { return nil }
        return plan.steps[activeStepIndex]
    }

    func startLocationUpdates() {
        locationManager.requestWhenInUseAuthorization()
        locationManager.startUpdatingLocation()
    }

    func stopLocationUpdates() {
        if !isNavigating {
            locationManager.stopUpdatingLocation()
        }
    }

    /// 搜索目的地 POI（高德 v3/place/text）
    func searchPOI(keyword: String) async {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else {
            searchResults = []
            return
        }
        guard hasKey else {
            routeError = "请先在「设置 → 高德导航 Key」填入你的高德 Web 服务 Key"
            return
        }
        isSearching = true
        routeError = nil
        defer { isSearching = false }

        var comps = URLComponents(string: "https://restapi.amap.com/v3/place/text")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "key", value: amapKey.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "keywords", value: kw),
            URLQueryItem(name: "offset", value: "15"),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "extensions", value: "base")
        ]
        if let loc = currentGcjCoord {
            items.append(URLQueryItem(name: "location", value: String(format: "%.6f,%.6f", loc.longitude, loc.latitude)))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                routeError = "高德搜索响应解析失败"
                return
            }
            guard JSONValue.string(json["status"]) == "1" else {
                routeError = "高德接口拒绝：\(JSONValue.string(json["info"]) ?? "请核对高德 Web 服务 Key")"
                return
            }
            let pois = json["pois"] as? [[String: Any]] ?? []
            searchResults = pois.compactMap { row in
                guard let locStr = JSONValue.string(row["location"]) else { return nil }
                let parts = locStr.split(separator: ",")
                guard parts.count == 2, let lon = Double(parts[0]), let lat = Double(parts[1]) else { return nil }
                let id = JSONValue.string(row["id"]) ?? UUID().uuidString
                let name = JSONValue.string(row["name"]) ?? kw
                let addr = JSONValue.string(row["address"]) ?? ""
                let dist = JSONValue.string(row["adname"]) ?? JSONValue.string(row["cityname"]) ?? ""
                let dMeters: Int? = currentGcjCoord.map { origin in
                    Int(CLLocation(latitude: origin.latitude, longitude: origin.longitude)
                        .distance(from: CLLocation(latitude: lat, longitude: lon)))
                }
                return AmapPOI(id: id, name: name, address: addr, district: dist, latitude: lat, longitude: lon, distanceMeters: dMeters)
            }
        } catch {
            routeError = "搜索网络异常：\(error.localizedDescription)"
        }
    }

    /// 规划电动车路线（高德 v5/direction/electrobike）
    func planRoute(to destination: AmapPOI, fallbackOrigin: CLLocationCoordinate2D? = nil) async {
        guard hasKey else {
            routeError = "请先配置高德 Web 服务 Key"
            return
        }
        guard let origin = currentGcjCoord ?? fallbackOrigin else {
            routeError = "尚未获取到当前 GPS 位置，请确认已开启定位权限"
            startLocationUpdates()
            return
        }

        isRouting = true
        routeError = nil
        activeDestination = destination
        defer { isRouting = false }

        var comps = URLComponents(string: routeMode.endpoint)
        comps?.queryItems = [
            URLQueryItem(name: "key", value: amapKey.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "origin", value: String(format: "%.6f,%.6f", origin.longitude, origin.latitude)),
            URLQueryItem(name: "destination", value: String(format: "%.6f,%.6f", destination.longitude, destination.latitude)),
            URLQueryItem(name: "show_fields", value: "polyline,cost,navi")
        ]
        guard let url = comps?.url else { return }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                routeError = "高德路线数据解析失败"
                return
            }
            guard JSONValue.string(json["status"]) == "1",
                  let route = json["route"] as? [String: Any],
                  let paths = route["paths"] as? [[String: Any]],
                  let firstPath = paths.first else {
                routeError = "路线规划失败：\(JSONValue.string(json["info"]) ?? "无可用路径")"
                return
            }

            let totalDist = JSONValue.int(firstPath["distance"]) ?? 0
            let costObj = firstPath["cost"] as? [String: Any]
            let totalDur = JSONValue.int(costObj?["duration"] ?? firstPath["duration"]) ?? 0
            let rawSteps = firstPath["steps"] as? [[String: Any]] ?? []

            var steps: [AmapRouteStep] = []
            var allCoords: [CLLocationCoordinate2D] = []

            for (idx, row) in rawSteps.enumerated() {
                let instruction = JSONValue.string(row["instruction"]) ?? "沿当前道路行驶"
                let road = JSONValue.string(row["road_name"] ?? row["road"]) ?? ""
                let dist = JSONValue.int(row["step_distance"] ?? row["distance"]) ?? 0
                let stepCost = row["cost"] as? [String: Any]
                let dur = JSONValue.int(stepCost?["duration"] ?? row["duration"]) ?? 0
                let navi = row["navi"] as? [String: Any]
                let action = JSONValue.string(navi?["action"] ?? row["action"]) ?? ""
                let polyStr = JSONValue.string(row["polyline"] ?? navi?["polyline"]) ?? ""
                let coords = Self.parsePolyline(polyStr)
                allCoords.append(contentsOf: coords)

                steps.append(AmapRouteStep(
                    id: idx,
                    instruction: instruction,
                    roadName: road,
                    action: action,
                    distanceMeters: dist,
                    durationSeconds: dur,
                    coordinates: coords
                ))
            }

            let plan = AmapRoutePlan(
                modeTitle: routeMode.rawValue,
                destinationName: destination.name,
                totalDistanceMeters: totalDist,
                totalDurationSeconds: totalDur,
                steps: steps,
                fullPolyline: allCoords
            )
            activePlan = plan
            activeStepIndex = 0
            remainingDistanceMeters = totalDist
            distanceToNextTurnMeters = steps.first?.distanceMeters ?? totalDist
            DiagnosticsStore.log("NAVI", "高德规划成功：→ \(destination.name) \(plan.distanceText) / \(plan.durationText)", level: .ok)
        } catch {
            routeError = "路径规划网络异常：\(error.localizedDescription)"
        }
    }

    func startNavigation() {
        guard let plan = activePlan, !plan.steps.isEmpty else { return }
        isNavigating = true
        activeStepIndex = 0
        lastSpokenStepIndex = -1
        startLocationUpdates()
        speak("开始前往\(plan.destinationName)，全程\(plan.distanceText)，预计\(plan.durationText)。\(plan.steps[0].instruction)")
        lastSpokenStepIndex = 0
    }

    func stopNavigation() {
        isNavigating = false
        speechSynthesizer.stopSpeaking(at: .immediate)
    }

    func clearRoute() {
        stopNavigation()
        activePlan = nil
        activeDestination = nil
        activeStepIndex = 0
        remainingDistanceMeters = 0
        distanceToNextTurnMeters = 0
    }

    /// 构造高德地图 App 跳转链接（备用外部导航）
    func externalAmapURL(for dest: AmapPOI) -> URL? {
        let encodedName = dest.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "目的地"
        let modeCode = (routeMode == .driving) ? 0 : 3 // 3=骑行/电动车
        let str = String(
            format: "iosamap://path?sourceApplication=ZeehoLite&dlat=%.6f&dlon=%.6f&dname=%@&dev=0&t=%d",
            dest.latitude, dest.longitude, encodedName, modeCode
        )
        return URL(string: str)
    }

    // MARK: - 实时导航步进与偏航重算

    private func updateNavigationProgress(gcjCoord: CLLocationCoordinate2D) {
        guard isNavigating, let plan = activePlan, !plan.steps.isEmpty else { return }
        let userLoc = CLLocation(latitude: gcjCoord.latitude, longitude: gcjCoord.longitude)

        // 检查是否到达终点（35米内）
        if let endCoord = plan.fullPolyline.last {
            let endDist = userLoc.distance(from: CLLocation(latitude: endCoord.latitude, longitude: endCoord.longitude))
            if endDist < 35 {
                speak("已到达目的地\(plan.destinationName)，本次导航结束")
                stopNavigation()
                return
            }
        }

        // 查找离当前位置最近的路段
        var bestStep = activeStepIndex
        var minDist = Double.greatestFiniteMagnitude
        let searchEnd = min(plan.steps.count - 1, activeStepIndex + 3)
        if activeStepIndex <= searchEnd {
            for idx in activeStepIndex...searchEnd {
                for pt in plan.steps[idx].coordinates {
                    let d = userLoc.distance(from: CLLocation(latitude: pt.latitude, longitude: pt.longitude))
                    if d < minDist {
                        minDist = d
                        bestStep = idx
                    }
                }
            }
        }

        // 偏航检测：距离路线超过 80 米且距上次重算 > 12 秒，自动重算
        if minDist > 80, let dest = activeDestination, Date().timeIntervalSince(lastRerouteAt) > 12 {
            lastRerouteAt = Date()
            speak("您已偏航，正在重新为您规划路线")
            Task {
                await self.planRoute(to: dest)
                if self.activePlan != nil {
                    self.activeStepIndex = 0
                    self.lastSpokenStepIndex = 0
                }
            }
            return
        }

        if bestStep != activeStepIndex {
            activeStepIndex = bestStep
        }

        let step = plan.steps[activeStepIndex]
        if let stepEnd = step.coordinates.last {
            distanceToNextTurnMeters = Int(userLoc.distance(from: CLLocation(latitude: stepEnd.latitude, longitude: stepEnd.longitude)))
        }
        let tailRemain = plan.steps.dropFirst(activeStepIndex + 1).reduce(0) { $0 + $1.distanceMeters }
        remainingDistanceMeters = max(0, distanceToNextTurnMeters + tailRemain)

        if activeStepIndex != lastSpokenStepIndex {
            lastSpokenStepIndex = activeStepIndex
            speak(step.instruction)
        }
    }

    private func speak(_ text: String) {
        guard voiceEnabled, !text.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.52
        speechSynthesizer.stopSpeaking(at: .word)
        speechSynthesizer.speak(utterance)
    }

    private static func parsePolyline(_ raw: String) -> [CLLocationCoordinate2D] {
        guard !raw.isEmpty else { return [] }
        return raw.split(separator: ";").compactMap { pair in
            let parts = pair.split(separator: ",")
            guard parts.count == 2, let lon = Double(parts[0]), let lat = Double(parts[1]) else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
    }
}

extension AmapNavigationManager: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0 else { return }
        let gcj = ChinaCoordTransform.wgs84ToGcj02(loc.coordinate)
        let speedKph = loc.speed >= 0 ? loc.speed * 3.6 : 0
        let course = loc.course >= 0 ? loc.course : 0
        Task { @MainActor in
            self.currentGcjCoord = gcj
            self.currentSpeedKph = speedKph
            self.currentHeading = course
            self.locationStatusText = String(format: "GPS 正常 · %.0f km/h", speedKph)
            self.updateNavigationProgress(gcjCoord: gcj)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.locationStatusText = "定位暂不可用：\(error.localizedDescription)"
        }
    }
}
