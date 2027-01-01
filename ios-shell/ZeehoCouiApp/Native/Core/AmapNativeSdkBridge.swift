import CoreLocation
import Foundation
import SwiftUI
import UIKit

/// 高德原生 iOS SDK（AMapFoundationKit + AMapNaviKit[含 3D MAMapKit] + AMapSearchKit）统一运行时与双引擎桥接层。
/// 所有底层 Objective-C SDK 选择器已封装在 `ZeehoAmapAdapter.h/.m` 中，Swift 侧只依赖纯强类型 Foundation/UIKit 接口。
@MainActor
enum AmapNativeSdkRuntime {
    static var isCompiledWithSdk: Bool {
        ZeehoAmapAdapter.isSdkCompiled()
    }

    /// 当前运行包的真实 Bundle Identifier（自签/全能签修改包名后会实时反映，便于一键复制去高德开放平台绑定）
    static var currentBundleIdentifier: String {
        Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "io.github.Tam.zeehocoui.ios"
    }

    @discardableResult
    static func ensureConfigured(apiKey: String) -> Bool {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let ok = ZeehoAmapAdapter.configure(apiKey: trimmed)
        if ok {
            DiagnosticsStore.log("AMAP", "高德原生 iOS SDK 已就绪（BundleID=\(currentBundleIdentifier)）", level: .ok)
        }
        return ok
    }
}

/// 活跃高德原生 3D 地图视图的抓图中心（供 OffscreenNavigationCastEngine 亮屏抓取真实高德 3D 路况帧推给车机）
@MainActor
final class AmapNativeLiveMapSnapshotHub {
    static let shared = AmapNativeLiveMapSnapshotHub()

    private weak var activeHostView: ZeehoAmapMapHostView?

    var hasActiveMapView: Bool {
        guard let v = activeHostView else { return false }
        return v.window != nil && v.bounds.width >= 32 && v.bounds.height >= 32
    }

    func register(view: ZeehoAmapMapHostView) {
        activeHostView = view
    }

    func unregister(view: ZeehoAmapMapHostView) {
        if activeHostView === view {
            activeHostView = nil
        }
    }

    func captureSnapshot(completion: @escaping (UIImage?) -> Void) {
        guard let view = activeHostView, view.window != nil else {
            completion(nil)
            return
        }
        view.captureSnapshot { img in
            completion(img)
        }
    }
}

/// 原生高德导航实时转向引导数据（由 AMapNaviInfo 经 ZeehoAmapNaviAdapter 桥接而来）
struct AmapNativeLiveGuidance: Equatable {
    let iconSymbol: String
    let actionLabel: String
    let nextRoadName: String
    let segmentRemainMeters: Int
    let routeRemainMeters: Int
    let routeRemainSeconds: Int
}

// MARK: - 1. 原生高德 3D 矢量地图 SwiftUI 封装（ZeehoAmapMapHostView）

struct AmapNativeMapRepresentable: UIViewRepresentable {
    let apiKey: String
    let darkStyle: Bool
    let showTraffic: Bool
    let isNavigating: Bool
    let vehicleCoord: CLLocationCoordinate2D?
    let vehicleTitle: String
    let destinationCoord: CLLocationCoordinate2D?
    let destinationTitle: String
    let routePolyline: [CLLocationCoordinate2D]
    let focusCoord: CLLocationCoordinate2D?
    let focusToken: Int
    let heading: Double
    let overviewMode: Bool
    var recenterToken: Int = 0
    var resetNorthToken: Int = 0
    var onCameraStateChanged: ((Double, Bool) -> Void)? = nil
    var onAuthError: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> ZeehoAmapMapHostView {
        let initial = focusCoord ?? vehicleCoord
        let host = ZeehoAmapMapHostView(
            apiKey: apiKey,
            darkStyle: darkStyle,
            showTraffic: showTraffic,
            isNavigating: isNavigating,
            hasInitialPos: initial != nil,
            initialLat: initial?.latitude ?? 0,
            initialLon: initial?.longitude ?? 0
        )
        host.onAuthError = onAuthError
        host.onCameraStateChanged = onCameraStateChanged
        AmapNativeLiveMapSnapshotHub.shared.register(view: host)
        return host
    }

    func updateUIView(_ uiView: ZeehoAmapMapHostView, context: Context) {
        uiView.onAuthError = onAuthError
        uiView.onCameraStateChanged = onCameraStateChanged
        uiView.applyStyle(dark: darkStyle, showTraffic: showTraffic)

        let routeSig = Self.polylineSignature(routePolyline)
        if context.coordinator.lastRouteSignature != routeSig {
            context.coordinator.lastRouteSignature = routeSig
            let lats = routePolyline.map { NSNumber(value: $0.latitude) }
            let lons = routePolyline.map { NSNumber(value: $0.longitude) }
            uiView.updateRoute(latitudes: lats, longitudes: lons, fitOverview: overviewMode || !isNavigating)
        }

        let annSig = "\(vehicleCoord?.latitude ?? 0),\(vehicleCoord?.longitude ?? 0)|\(destinationCoord?.latitude ?? 0),\(destinationCoord?.longitude ?? 0)|\(vehicleTitle)|\(destinationTitle)"
        if context.coordinator.lastAnnotationSignature != annSig {
            context.coordinator.lastAnnotationSignature = annSig
            uiView.updateMarkers(
                hasVehicle: vehicleCoord != nil,
                vehicleLat: vehicleCoord?.latitude ?? 0,
                vehicleLon: vehicleCoord?.longitude ?? 0,
                vehicleTitle: vehicleTitle,
                hasDestination: destinationCoord != nil,
                destLat: destinationCoord?.latitude ?? 0,
                destLon: destinationCoord?.longitude ?? 0,
                destTitle: destinationTitle
            )
        }

        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            if let fc = focusCoord {
                uiView.focus(lat: fc.latitude, lon: fc.longitude, zoom: isNavigating ? 17.2 : 16.0, overview: overviewMode)
            } else if overviewMode {
                uiView.focus(lat: 0, lon: 0, zoom: 0, overview: true)
            }
        }

        if context.coordinator.lastRecenterToken != recenterToken {
            context.coordinator.lastRecenterToken = recenterToken
            if recenterToken > 0 {
                uiView.recenterAndToggleTracking()
            }
        }

        if context.coordinator.lastResetNorthToken != resetNorthToken {
            context.coordinator.lastResetNorthToken = resetNorthToken
            if resetNorthToken > 0 {
                uiView.resetNorth()
            }
        }

        uiView.updateNavigationCamera(active: isNavigating, overview: overviewMode, heading: heading)
    }

    static func dismantleUIView(_ uiView: ZeehoAmapMapHostView, coordinator: Coordinator) {
        AmapNativeLiveMapSnapshotHub.shared.unregister(view: uiView)
        uiView.cleanup()
    }

    private static func polylineSignature(_ pts: [CLLocationCoordinate2D]) -> String {
        guard let first = pts.first, let last = pts.last else { return "empty" }
        return "\(pts.count):\(String(format: "%.5f,%.5f", first.latitude, first.longitude))-\(String(format: "%.5f,%.5f", last.latitude, last.longitude))"
    }

    final class Coordinator {
        var lastRouteSignature = ""
        var lastAnnotationSignature = ""
        var lastFocusToken = -1
        var lastRecenterToken = 0
        var lastResetNorthToken = 0
    }
}

// MARK: - 2. 原生高德搜索服务（POI 检索 + 骑行/驾车原生算路兜底）

@MainActor
final class AmapNativeSearchService {
    static let shared = AmapNativeSearchService()
    private let adapter = ZeehoAmapSearchAdapter()

    func searchPOI(keyword: String, apiKey: String, near origin: CLLocationCoordinate2D?) async -> Result<[NativeNavPOI], Error> {
        await withCheckedContinuation { cont in
            adapter.searchPOI(
                keyword: keyword,
                apiKey: apiKey,
                hasOrigin: origin != nil,
                originLat: origin?.latitude ?? 0,
                originLon: origin?.longitude ?? 0
            ) { items, errMsg in
                if let errMsg, !errMsg.isEmpty {
                    cont.resume(returning: .failure(NSError(domain: "AmapNativeSearch", code: -1, userInfo: [NSLocalizedDescriptionKey: errMsg])))
                    return
                }
                let mapped: [NativeNavPOI] = (items ?? []).compactMap { dict in
                    guard let lat = (dict["lat"] as? NSNumber)?.doubleValue,
                          let lon = (dict["lon"] as? NSNumber)?.doubleValue else { return nil }
                    let uid = (dict["uid"] as? String) ?? UUID().uuidString
                    let name = (dict["name"] as? String) ?? keyword
                    let address = (dict["address"] as? String) ?? ""
                    let district = (dict["district"] as? String) ?? ""
                    let dMeters: Int? = origin.map { o in
                        Int(CLLocation(latitude: o.latitude, longitude: o.longitude)
                            .distance(from: CLLocation(latitude: lat, longitude: lon)))
                    }
                    return NativeNavPOI(
                        id: uid,
                        name: name,
                        address: address,
                        district: district,
                        latitude: lat,
                        longitude: lon,
                        distanceMeters: dMeters,
                        source: "amap-sdk"
                    )
                }
                cont.resume(returning: .success(mapped))
            }
        }
    }

    func searchRouteFallback(
        mode: NativeNavigationManager.TravelMode,
        origin: CLLocationCoordinate2D,
        destination: NativeNavPOI,
        apiKey: String
    ) async -> Result<NativeNavRoutePlan, Error> {
        let modeCode: Int = {
            switch mode {
            case .electrobike: return 0
            case .motorcycle: return 1
            case .car: return 2
            }
        }()
        return await withCheckedContinuation { cont in
            adapter.searchRoute(
                mode: modeCode,
                apiKey: apiKey,
                originLat: origin.latitude,
                originLon: origin.longitude,
                destLat: destination.latitude,
                destLon: destination.longitude
            ) { dict, errMsg in
                if let errMsg, !errMsg.isEmpty {
                    cont.resume(returning: .failure(NSError(domain: "AmapNativeSearch", code: -2, userInfo: [NSLocalizedDescriptionKey: errMsg])))
                    return
                }
                guard let dict, let rawSteps = dict["steps"] as? [[String: Any]], !rawSteps.isEmpty else {
                    cont.resume(returning: .failure(NSError(domain: "AmapNativeSearch", code: -3, userInfo: [NSLocalizedDescriptionKey: "高德原生搜索未返回可用路径"])))
                    return
                }
                let totalDist = (dict["distance"] as? NSNumber)?.intValue ?? 0
                let totalDur = max(60, (dict["duration"] as? NSNumber)?.intValue ?? 60)
                var steps: [NativeNavStep] = []
                var allCoords: [CLLocationCoordinate2D] = []
                for (idx, row) in rawSteps.enumerated() {
                    let instr = (row["instruction"] as? String) ?? "沿当前道路行驶"
                    let road = (row["road"] as? String) ?? ""
                    let action = (row["action"] as? String) ?? "直行"
                    let dist = (row["distance"] as? NSNumber)?.intValue ?? 0
                    let dur = max(10, (row["duration"] as? NSNumber)?.intValue ?? 10)
                    let poly = (row["polyline"] as? String) ?? ""
                    let coords = Self.parsePolyline(poly)
                    allCoords.append(contentsOf: coords)
                    steps.append(NativeNavStep(
                        id: idx,
                        instruction: instr,
                        roadName: road,
                        action: action.isEmpty ? "直行" : action,
                        distanceMeters: dist,
                        durationSeconds: dur,
                        coordinates: coords
                    ))
                }
                if allCoords.count < 2 {
                    allCoords = [origin, destination.coordinate]
                }
                let plan = NativeNavRoutePlan(
                    engineName: "高德原生SDK",
                    modeTitle: mode.rawValue,
                    destinationName: destination.name,
                    destinationCoordinate: destination.coordinate,
                    totalDistanceMeters: totalDist,
                    totalDurationSeconds: totalDur,
                    steps: steps,
                    fullPolyline: allCoords
                )
                cont.resume(returning: .success(plan))
            }
        }
    }

    private static func parsePolyline(_ raw: String) -> [CLLocationCoordinate2D] {
        guard !raw.isEmpty else { return [] }
        var out: [CLLocationCoordinate2D] = []
        for pair in raw.split(separator: ";") {
            let xy = pair.split(separator: ",")
            guard xy.count == 2, let lon = Double(xy[0]), let lat = Double(xy[1]),
                  lat.isFinite, lon.isFinite else { continue }
            out.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
        }
        return out
    }
}

// MARK: - 3. 原生高德导航引擎服务（电动车 EleBike -> 骑行 Ride 自动平滑兜底 + 驾车避高速）

@MainActor
final class AmapNativeNaviService {
    static let shared = AmapNativeNaviService()
    private let adapter = ZeehoAmapNaviAdapter()

    var onLiveGuidance: ((AmapNativeLiveGuidance) -> Void)?
    var onSpeak: ((String) -> Void)?
    var onArrived: (() -> Void)?

    private init() {
        adapter.onLiveGuidance = { [weak self] iconCode, roadName, segRemain, routeRemain, routeSec in
            let mapped = Self.mapIconCode(iconCode)
            let guidance = AmapNativeLiveGuidance(
                iconSymbol: mapped.symbol,
                actionLabel: mapped.label,
                nextRoadName: roadName,
                segmentRemainMeters: segRemain,
                routeRemainMeters: routeRemain,
                routeRemainSeconds: routeSec
            )
            self?.onLiveGuidance?(guidance)
        }
        adapter.onSpeak = { [weak self] text in
            self?.onSpeak?(text)
        }
        adapter.onArrived = { [weak self] in
            self?.onArrived?()
        }
    }

    func planRoute(
        mode: NativeNavigationManager.TravelMode,
        origin: CLLocationCoordinate2D,
        destination: NativeNavPOI,
        apiKey: String
    ) async -> Result<NativeNavRoutePlan, Error> {
        switch mode {
        case .motorcycle:
            return await calculateSingle(modeCode: 1, engineLabel: "高德原生摩托车", origin: origin, destination: destination, apiKey: apiKey)
        case .electrobike:
            let ele = await calculateSingle(modeCode: 0, engineLabel: "高德原生电动自行车", origin: origin, destination: destination, apiKey: apiKey)
            if case .success = ele { return ele }
            DiagnosticsStore.log("AMAP", "原生电动自行车算路未开通或失败，自动降级至高德原生骑行引擎", level: .warn)
            return await calculateSingle(modeCode: 3, engineLabel: "高德原生电动自行车", origin: origin, destination: destination, apiKey: apiKey)
        case .car:
            return await calculateSingle(modeCode: 2, engineLabel: "高德原生汽车", origin: origin, destination: destination, apiKey: apiKey)
        }
    }

    func startGPSNavi() {
        let hasBg = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true
        adapter.startGPSNavi(allowsBackground: hasBg)
    }

    func stopNavi() {
        adapter.stopNavi()
    }

    private func calculateSingle(
        modeCode: Int,
        engineLabel: String,
        origin: CLLocationCoordinate2D,
        destination: NativeNavPOI,
        apiKey: String
    ) async -> Result<NativeNavRoutePlan, Error> {
        await withCheckedContinuation { cont in
            adapter.calculateRoute(
                mode: modeCode,
                apiKey: apiKey,
                originLat: origin.latitude,
                originLon: origin.longitude,
                destLat: destination.latitude,
                destLon: destination.longitude
            ) { dict, errMsg in
                if let errMsg, !errMsg.isEmpty {
                    cont.resume(returning: .failure(NSError(domain: "AmapNativeNavi", code: -1, userInfo: [NSLocalizedDescriptionKey: errMsg])))
                    return
                }
                guard let dict else {
                    cont.resume(returning: .failure(NSError(domain: "AmapNativeNavi", code: -2, userInfo: [NSLocalizedDescriptionKey: "高德原生导航未返回路线"])))
                    return
                }
                let totalLen = (dict["length"] as? NSNumber)?.intValue ?? 0
                let totalTime = max(60, (dict["time"] as? NSNumber)?.intValue ?? 60)
                let allCoords = Self.zipCoords(lats: dict["lats"] as? [NSNumber] ?? [], lons: dict["lons"] as? [NSNumber] ?? [])
                let rawSegs = dict["segments"] as? [[String: Any]] ?? []
                var steps: [NativeNavStep] = []
                for (idx, seg) in rawSegs.enumerated() {
                    let iconCode = (seg["iconType"] as? NSNumber)?.intValue ?? 9
                    let mapped = Self.mapIconCode(iconCode)
                    let road = (seg["roadName"] as? String) ?? ""
                    let len = max(0, (seg["length"] as? NSNumber)?.intValue ?? 0)
                    let sec = max(5, (seg["time"] as? NSNumber)?.intValue ?? 5)
                    let segCoords = Self.zipCoords(lats: seg["lats"] as? [NSNumber] ?? [], lons: seg["lons"] as? [NSNumber] ?? [])
                    let distStr = NativeNavRoutePlan.formatDistance(len)
                    let instr = road.isEmpty
                        ? "\(mapped.label)，行驶 \(distStr)"
                        : "\(mapped.label)进入\(road)，行驶 \(distStr)"
                    steps.append(NativeNavStep(
                        id: idx,
                        instruction: instr,
                        roadName: road,
                        action: mapped.label,
                        distanceMeters: len,
                        durationSeconds: sec,
                        coordinates: segCoords
                    ))
                }
                if steps.isEmpty {
                    steps.append(NativeNavStep(
                        id: 0,
                        instruction: "沿高德规划路线前往\(destination.name)",
                        roadName: "",
                        action: "直行",
                        distanceMeters: totalLen,
                        durationSeconds: totalTime,
                        coordinates: allCoords
                    ))
                }
                let plan = NativeNavRoutePlan(
                    engineName: engineLabel,
                    modeTitle: engineLabel,
                    destinationName: destination.name,
                    destinationCoordinate: destination.coordinate,
                    totalDistanceMeters: totalLen,
                    totalDurationSeconds: totalTime,
                    steps: steps,
                    fullPolyline: allCoords.count >= 2 ? allCoords : [origin, destination.coordinate]
                )
                DiagnosticsStore.log("AMAP", "高德原生导航算路成功（\(engineLabel)）：\(plan.distanceText) / \(plan.durationText)", level: .ok)
                cont.resume(returning: .success(plan))
            }
        }
    }

    private static func zipCoords(lats: [NSNumber], lons: [NSNumber]) -> [CLLocationCoordinate2D] {
        let count = min(lats.count, lons.count)
        guard count > 0 else { return [] }
        var out: [CLLocationCoordinate2D] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let lat = lats[i].doubleValue
            let lon = lons[i].doubleValue
            if lat.isFinite && lon.isFinite {
                out.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        }
        return out
    }

    /// 对齐 AMapNaviIconType 整数枚举值（AMapNaviCommonObj.h）
    static func mapIconCode(_ code: Int) -> (symbol: String, label: String) {
        switch code {
        case 2: return ("arrow.turn.up.left", "左转")
        case 3: return ("arrow.turn.up.right", "右转")
        case 4, 65: return ("arrow.up.left", "左前方行驶")
        case 5, 66: return ("arrow.up.right", "右前方行驶")
        case 6: return ("arrow.uturn.left", "左后方转弯")
        case 7: return ("arrow.uturn.right", "右后方转弯")
        case 8, 19: return ("arrow.uturn.down", "掉头")
        case 11, 12, 17, 18, 21, 22, 23, 24, 25, 26, 27, 28:
            return ("arrow.triangle.2.circlepath", "通过环岛")
        case 15: return ("flag.checkered", "到达目的地")
        default: return ("arrow.up", "沿道路直行")
        }
    }
}
