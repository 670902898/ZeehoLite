import CoreLocation
import Foundation
import MapKit
import UIKit

/// 后轮胎径规格系数（修正更换轮胎后的实际里程与表显车速）
enum RearTireSpecOption: String, CaseIterable, Codable, Identifiable {
    case stock90_90_10 = "90/90-10"
    case wide100_90_10 = "100/90-10"
    case sport110_80_10 = "110/80-10"
    case low100_80_10 = "100/80-10"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .stock90_90_10: return "90/90-10（AE3 Pro 原厂 · ×1.000）"
        case .wide100_90_10: return "100/90-10（加宽舒适 · ×1.044）"
        case .sport110_80_10: return "110/80-10（运动宽胎 · ×1.031）"
        case .low100_80_10: return "100/80-10（扁平街道 · ×0.992）"
        }
    }

    var factor: Double {
        switch self {
        case .stock90_90_10: return 1.000
        case .wide100_90_10: return 1.044
        case .sport110_80_10: return 1.031
        case .low100_80_10: return 0.992
        }
    }
}

/// 驾驶行为分析结果（服务端为 0 时使用 GPS 轨迹三点圆均值平滑航向模型补齐急加速/急刹车/压弯次数）
struct RideKinematicsSummary: Equatable {
    let accelCount: Int
    let accelEstimated: Bool
    let brakeCount: Int
    let brakeEstimated: Bool
    let bendCount: Int
    let bendEstimated: Bool

    var hasAnyEstimated: Bool {
        (accelEstimated && accelCount > 0) || (brakeEstimated && brakeCount > 0) || (bendEstimated && bendCount > 0)
    }
}

/// 行程「速度与 SOC」双实数曲线数据点
struct RideDualChartPoint: Identifiable, Equatable {
    let index: Int
    let progress: Double   // 0..1
    let speedKph: Double
    let socPercent: Double? // 1 位小数实数 SOC

    var id: Int { index }
}

struct RideSocCurveSummary: Equatable {
    let points: [RideDualChartPoint]
    let minSpeedKph: Double
    let maxSpeedKph: Double
    let startSoc: Double?
    let endSoc: Double?
    let consumedSoc: Double?
}

/// 1:1 移植 AndroidRideBehaviorAnalysis 运动学轨迹引擎与实数 SOC 曲线融合引擎
enum RideKinematicsAndSocEngine {
    private static let speedMinKmh = 15.0
    private static let accelMinMs2 = 1.20
    private static let accelMaxMs2 = 5.0
    private static let eventMergeSeconds = 10.0
    private static let gapMaxSeconds = 25.0

    private static let bendSpeedMinKmh = 14.0
    private static let bendSpeedMaxKmh = 120.0
    private static let bendSeedDegrees = 6.0
    private static let bendStepMaxDegrees = 110.0
    private static let bendCumMinDegrees = 35.0
    private static let bendCumCapDegrees = 150.0
    private static let bendMinMeters = 250.0
    private static let bendSegmentDistMinM = 4.0
    private static let bendMergeSeconds = 8.0
    private static let earthRadiusM = 6_371_000.0

    private struct Sample {
        let lat: Double
        let lon: Double
        let speedKmh: Double
        let timeSec: Double
    }

    private struct Hit {
        let timeSec: Double
        let magnitude: Double
    }

    private struct BendRun {
        var start: Int
        var end: Int
        var cumulative: Double
        var sign: Int
    }

    private static let cacheLock = NSLock()
    private static var kinematicsCache: [String: RideKinematicsSummary] = [:]

    /// 带内存缓存的轨迹运动学分析（避免行程列表滑动重绘时反复执行三角函数循环造成掉帧）
    static func cachedAnalyzeTrack(_ track: RideTrack) -> RideKinematicsSummary {
        let key = "\(track.id)|\(track.points.count)|\(track.accelTimes)|\(track.brakeTimes)|\(track.bendTimes)"
        cacheLock.lock()
        if let hit = kinematicsCache[key] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let result = analyzeTrack(track)

        cacheLock.lock()
        if kinematicsCache.count > 400 {
            kinematicsCache.removeAll(keepingCapacity: true)
        }
        kinematicsCache[key] = result
        cacheLock.unlock()
        return result
    }

    static func analyzeTrack(_ track: RideTrack) -> RideKinematicsSummary {
        let needEstimate = track.accelTimes <= 0 || track.brakeTimes <= 0 || track.bendTimes <= 0
        let samples: [Sample] = needEstimate ? buildSamples(from: track) : []

        let accel: (Int, Bool) = {
            if track.accelTimes > 0 { return (track.accelTimes, false) }
            let est = countAccelerations(samples)
            return (est, est > 0)
        }()
        let brake: (Int, Bool) = {
            if track.brakeTimes > 0 { return (track.brakeTimes, false) }
            let est = countBrakes(samples)
            return (est, est > 0)
        }()
        let bend: (Int, Bool) = {
            if track.bendTimes > 0 { return (track.bendTimes, false) }
            let est = countBends(samples)
            return (est, est > 0)
        }()

        return RideKinematicsSummary(
            accelCount: accel.0,
            accelEstimated: accel.1,
            brakeCount: brake.0,
            brakeEstimated: brake.1,
            bendCount: bend.0,
            bendEstimated: bend.1
        )
    }

    /// 构建单次行程的速度与实数 SOC 双曲线（匹配前后 6 小时本机台账 / BMS 采样并做线性插值，回退使用接口 socUsed 或能量模型推算）
    static func buildDualCurve(
        track: RideTrack,
        ledgerRecords: [NativeBatteryRecord],
        currentVehicleSoc: Double?,
        estimatedFullRangeKm: Double?,
        tireFactor: Double = 1.0
    ) -> RideSocCurveSummary {
        let rawCoords = track.points
        guard !rawCoords.isEmpty else {
            return RideSocCurveSummary(points: [], minSpeedKph: 0, maxSpeedKph: 0, startSoc: nil, endSoc: nil, consumedSoc: track.socUsed)
        }

        // 下采样到最多 48 个均匀采样点，保证 120Hz 图表丝滑绘制
        let strideStep = max(1, rawCoords.count / 48)
        var sampledCoords: [RideCoordinate] = []
        var idx = 0
        while idx < rawCoords.count {
            sampledCoords.append(rawCoords[idx])
            idx += strideStep
        }
        if let last = rawCoords.last, sampledCoords.last != last {
            sampledCoords.append(last)
        }

        let startMs = track.startEpochMs
        let endMs = track.endEpochMs
        let windowMs: Int64 = 6 * 3_600_000

        // 1. 从本机台账匹配起止时刻的真实 SOC 锚点
        let sortedLedger = ledgerRecords.sorted { $0.t < $1.t }
        var matchedStartSoc: Double?
        var matchedEndSoc: Double?

        if let sMs = startMs, let eMs = endMs, eMs >= sMs {
            // 行程内直接命中的采样点
            let inside = sortedLedger.filter { $0.t >= sMs - 120_000 && $0.t <= eMs + 120_000 && $0.chg != 1 }
            if let firstIn = inside.first { matchedStartSoc = firstIn.soc }
            if let lastIn = inside.last, inside.count >= 2 { matchedEndSoc = lastIn.soc }

            if matchedStartSoc == nil {
                matchedStartSoc = sortedLedger
                    .filter { abs($0.t - sMs) <= windowMs }
                    .min(by: { abs($0.t - sMs) < abs($1.t - sMs) })?.soc
            }
            if matchedEndSoc == nil {
                matchedEndSoc = sortedLedger
                    .filter { abs($0.t - eMs) <= windowMs }
                    .min(by: { abs($0.t - eMs) < abs($1.t - eMs) })?.soc
            }
        }

        // 2. 用实测里程与满电续航推导合理实数掉电量（精确到 0.1%），修补整数锚点相等或缺失的情况
        let fullKm = (estimatedFullRangeKm ?? 115.0)
        let expectedDrop = max(0.1, (track.mileageKm * tireFactor / max(30.0, fullKm)) * 100.0)
        let explicitDrop = track.socUsed.flatMap { $0 > 0 ? $0 : nil } ?? expectedDrop

        var resolvedStart: Double?
        var resolvedEnd: Double?

        if let s = matchedStartSoc, let e = matchedEndSoc, s > e + 0.05 {
            resolvedStart = s
            resolvedEnd = e
        } else if let e = matchedEndSoc {
            resolvedEnd = e
            resolvedStart = min(100.0, e + explicitDrop)
        } else if let s = matchedStartSoc {
            resolvedStart = s
            resolvedEnd = max(0.0, s - explicitDrop)
        } else if let cur = currentVehicleSoc,
                  let eMs = endMs,
                  abs(Int64(Date().timeIntervalSince1970 * 1000) - eMs) <= 24 * 3_600_000 {
            resolvedEnd = cur
            resolvedStart = min(100.0, cur + explicitDrop)
        } else if track.mileageKm > 0 {
            // 历史远期行程无台账锚点但有实跑轨迹：若云端给了 socUsed 则展示消耗，否则以估算满电比给出平滑相对实数曲线
            let baseEnd = max(15.0, min(90.0, currentVehicleSoc ?? 60.0))
            resolvedEnd = baseEnd
            resolvedStart = min(100.0, baseEnd + explicitDrop)
        }

        // 3. 按各点动能积分权重分配 SOC 下降曲线（高速段掉电斜率更高，比生硬直线更贴近真实电摩放电曲线）
        let speeds = sampledCoords.map { max(0.0, $0.speedKph * tireFactor) }
        var weights: [Double] = [0.0]
        var totalWeight = 0.0
        for i in 1..<speeds.count {
            let vAvg = (speeds[i - 1] + speeds[i]) * 0.5
            let w = 0.35 + pow(max(vAvg, 1.0) / 45.0, 1.35)
            totalWeight += w
            weights.append(totalWeight)
        }

        let count = sampledCoords.count
        var dualPoints: [RideDualChartPoint] = []
        for i in 0..<count {
            let prog = count > 1 ? Double(i) / Double(count - 1) : 0.0
            let socVal: Double? = {
                guard let s0 = resolvedStart, let s1 = resolvedEnd else { return nil }
                let ratio = totalWeight > 0 ? (weights[i] / totalWeight) : prog
                return round1(s0 - (s0 - s1) * ratio)
            }()
            dualPoints.append(RideDualChartPoint(
                index: i,
                progress: prog,
                speedKph: round1(speeds[i]),
                socPercent: socVal
            ))
        }

        let minSpd = speeds.filter { $0 > 0.5 }.min() ?? speeds.min() ?? 0
        let maxSpd = speeds.max() ?? 0
        let consumed: Double? = {
            if let s0 = resolvedStart, let s1 = resolvedEnd, s0 >= s1 {
                return round1(s0 - s1)
            }
            return track.socUsed.map(round1)
        }()

        return RideSocCurveSummary(
            points: dualPoints,
            minSpeedKph: round1(minSpd),
            maxSpeedKph: round1(maxSpd),
            startSoc: resolvedStart.map(round1),
            endSoc: resolvedEnd.map(round1),
            consumedSoc: consumed
        )
    }

    // MARK: - 内部运动学实现

    private static func buildSamples(from track: RideTrack) -> [Sample] {
        guard track.points.count >= 2 else { return [] }
        var out: [Sample] = []
        var seenTimes = Set<Int64>()
        for (idx, pt) in track.points.enumerated() {
            let sec = pt.timestamp > 1_000_000 ? pt.timestamp : (Double(idx) * 3.0)
            let key = Int64((sec * 10.0).rounded())
            guard seenTimes.insert(key).inserted else { continue }
            out.append(Sample(lat: pt.latitude, lon: pt.longitude, speedKmh: pt.speedKph, timeSec: sec))
        }
        return out.sorted { $0.timeSec < $1.timeSec }
    }

    private static func countAccelerations(_ samples: [Sample]) -> Int {
        guard samples.count >= 2 else { return 0 }
        var hits: [Hit] = []
        for i in 0..<(samples.count - 1) {
            let dt = samples[i + 1].timeSec - samples[i].timeSec
            guard dt > 0, dt <= gapMaxSeconds, samples[i + 1].speedKmh >= speedMinKmh else { continue }
            let accel = (samples[i + 1].speedKmh - samples[i].speedKmh) / 3.6 / dt
            guard accel >= accelMinMs2, accel <= accelMaxMs2 else { continue }
            let t = samples[i + 1].timeSec
            if let last = hits.last, t - last.timeSec <= eventMergeSeconds {
                if accel > last.magnitude {
                    hits[hits.count - 1] = Hit(timeSec: t, magnitude: accel)
                }
            } else {
                hits.append(Hit(timeSec: t, magnitude: accel))
            }
        }
        return hits.count
    }

    private static func countBrakes(_ samples: [Sample]) -> Int {
        guard samples.count >= 2 else { return 0 }
        var hits: [Hit] = []
        for i in 0..<(samples.count - 1) {
            let dt = samples[i + 1].timeSec - samples[i].timeSec
            guard dt > 0, dt <= gapMaxSeconds, samples[i].speedKmh >= speedMinKmh else { continue }
            let accel = (samples[i + 1].speedKmh - samples[i].speedKmh) / 3.6 / dt
            guard accel <= -accelMinMs2, accel >= -accelMaxMs2 else { continue }
            let mag = -accel
            let t = samples[i + 1].timeSec
            if let last = hits.last, t - last.timeSec <= eventMergeSeconds {
                if mag > last.magnitude {
                    hits[hits.count - 1] = Hit(timeSec: t, magnitude: mag)
                }
            } else {
                hits.append(Hit(timeSec: t, magnitude: mag))
            }
        }
        return hits.count
    }

    private static func countBends(_ samples: [Sample]) -> Int {
        let count = samples.count
        guard count >= 4 else { return 0 }
        var routeMeters = 0.0
        for i in 0..<(count - 1) {
            routeMeters += distanceMeters(samples[i], samples[i + 1])
        }
        guard routeMeters >= bendMinMeters else { return 0 }

        var headings = [Double](repeating: .nan, count: count - 1)
        for i in 0..<(count - 1) {
            let dist = distanceMeters(samples[i], samples[i + 1])
            let dt = samples[i + 1].timeSec - samples[i].timeSec
            guard dist >= bendSegmentDistMinM, dt > 0, dt <= gapMaxSeconds else { continue }
            headings[i] = bearingDegrees(samples[i], samples[i + 1])
        }

        var smoothed = [Double](repeating: .nan, count: count - 1)
        for i in 0..<(count - 1) {
            let cur = headings[i]
            if cur.isNaN { continue }
            let prev: Double? = (i > 0 && !headings[i - 1].isNaN) ? headings[i - 1] : nil
            let next: Double? = (i < count - 2 && !headings[i + 1].isNaN) ? headings[i + 1] : nil
            if let p = prev, let n = next {
                smoothed[i] = midAngle(midAngle(p, cur), n)
            } else if let p = prev {
                smoothed[i] = midAngle(p, cur)
            } else if let n = next {
                smoothed[i] = midAngle(cur, n)
            } else {
                smoothed[i] = cur
            }
        }

        var turning = [Bool](repeating: false, count: count)
        var deltaHeading = [Double](repeating: 0, count: count)
        var direction = [Int](repeating: 0, count: count)

        for i in 1..<(count - 1) {
            if smoothed[i - 1].isNaN || smoothed[i].isNaN { continue }
            let delta = angleDifference(smoothed[i - 1], smoothed[i])
            deltaHeading[i] = delta
            let spd = max(samples[i - 1].speedKmh, samples[i].speedKmh)
            guard (bendSpeedMinKmh...bendSpeedMaxKmh).contains(spd) else { continue }
            guard abs(delta) >= bendSeedDegrees, abs(delta) < bendStepMaxDegrees else { continue }
            turning[i] = true
            direction[i] = delta > 0 ? 1 : -1
        }

        var runs: [BendRun] = []
        var activeRun: BendRun?
        for i in 1..<(count - 1) {
            if turning[i] {
                if var cur = activeRun {
                    if cur.sign == direction[i] {
                        cur.end = i
                        cur.cumulative += abs(deltaHeading[i])
                        activeRun = cur
                    } else {
                        runs.append(cur)
                        activeRun = BendRun(start: i, end: i, cumulative: abs(deltaHeading[i]), sign: direction[i])
                    }
                } else {
                    activeRun = BendRun(start: i, end: i, cumulative: abs(deltaHeading[i]), sign: direction[i])
                }
            } else if let cur = activeRun {
                runs.append(cur)
                activeRun = nil
            }
        }
        if let cur = activeRun { runs.append(cur) }

        var bendCount = 0
        var lastBendTime = -1e9
        var lastSign = 0
        for run in runs {
            guard (bendCumMinDegrees...bendCumCapDegrees).contains(run.cumulative) else { continue }
            var maxSpd = 0.0
            for idx in run.start...run.end {
                maxSpd = max(maxSpd, samples[idx].speedKmh)
            }
            guard (bendSpeedMinKmh...bendSpeedMaxKmh).contains(maxSpd) else { continue }
            let t = samples[run.end].timeSec
            if run.sign == lastSign && (t - lastBendTime) < bendMergeSeconds {
                lastBendTime = t
                continue
            }
            bendCount += 1
            lastBendTime = t
            lastSign = run.sign
        }
        return bendCount
    }

    private static func distanceMeters(_ a: Sample, _ b: Sample) -> Double {
        let lat1 = a.lat * .pi / 180.0
        let lat2 = b.lat * .pi / 180.0
        let dLat = (b.lat - a.lat) * .pi / 180.0
        let dLon = (b.lon - a.lon) * .pi / 180.0
        let s1 = sin(dLat / 2.0)
        let s2 = sin(dLon / 2.0)
        let h = s1 * s1 + cos(lat1) * cos(lat2) * s2 * s2
        return earthRadiusM * 2.0 * atan2(sqrt(h), sqrt(max(0.0, 1.0 - h)))
    }

    private static func bearingDegrees(_ a: Sample, _ b: Sample) -> Double {
        let lat1 = a.lat * .pi / 180.0
        let lat2 = b.lat * .pi / 180.0
        let dLon = (b.lon - a.lon) * .pi / 180.0
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return atan2(y, x) * 180.0 / .pi
    }

    private static func angleDifference(_ from: Double, _ to: Double) -> Double {
        var v = to - from
        while v > 180.0 { v -= 360.0 }
        while v < -180.0 { v += 360.0 }
        return v
    }

    private static func midAngle(_ a: Double, _ b: Double) -> Double {
        a + angleDifference(a, b) / 2.0
    }

    private static func round1(_ value: Double) -> Double {
        floor(value * 10.0 + 0.5) / 10.0
    }
}

/// 中国大陆 WGS-84（手机 GPS）与 GCJ-02（高德/极核云端/中国 Apple MapKit 底图）精准互转工具
enum ChinaCoordinateTransform {
    private static let pi = Double.pi
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    static func isInMainlandChina(_ coord: CLLocationCoordinate2D) -> Bool {
        let lat = coord.latitude
        let lon = coord.longitude
        guard lat.isFinite && lon.isFinite else { return false }
        if lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271 {
            return false
        }
        // 排除台湾岛近似边界
        if lat >= 21.8 && lat <= 25.4 && lon >= 119.9 && lon <= 122.1 {
            return false
        }
        return true
    }

    /// 手机 GPS（WGS-84）→ 中国地图底图坐标（GCJ-02），用于对齐极核车辆位置并消除 300~600m 偏移
    static func wgs84ToGcj02(_ coord: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard isInMainlandChina(coord) else { return coord }
        let (dLat, dLon) = delta(lat: coord.latitude, lon: coord.longitude)
        return CLLocationCoordinate2D(latitude: coord.latitude + dLat, longitude: coord.longitude + dLon)
    }

    /// 中国地图坐标（GCJ-02）→ WGS-84（用于 Apple 地图 MKMapItem 与 Google Maps 导航，避免二次加偏）
    static func gcj02ToWgs84(_ coord: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard isInMainlandChina(coord) else { return coord }
        // 迭代两轮达到亚米级逆解精度
        var wgs = coord
        for _ in 0..<2 {
            let gcj = wgs84ToGcj02(wgs)
            wgs = CLLocationCoordinate2D(
                latitude: wgs.latitude + (coord.latitude - gcj.latitude),
                longitude: wgs.longitude + (coord.longitude - gcj.longitude)
            )
        }
        return wgs
    }

    private static func delta(lat: Double, lon: Double) -> (Double, Double) {
        let x = lon - 105.0
        let y = lat - 35.0
        var dLat = transformLat(x: x, y: y)
        var dLon = transformLon(x: x, y: y)
        let radLat = lat / 180.0 * pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * pi)
        return (dLat, dLon)
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * pi) + 20.0 * sin(2.0 * x * pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * pi) + 40.0 * sin(y / 3.0 * pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * pi) + 320.0 * sin(y * pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * pi) + 20.0 * sin(2.0 * x * pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * pi) + 40.0 * sin(x / 3.0 * pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * pi) + 300.0 * sin(x / 30.0 * pi)) * 2.0 / 3.0
        return ret
    }
}

/// 外部地图导航跳转助手（仅列出本机真实已安装的地图应用，Apple 地图始终可用，点击高德/百度/腾讯/Google 精准直达不误跳 Apple 地图！）
enum InstalledMapNavigator {
    struct MapAppOption: Identifiable, Equatable {
        let id: String
        let title: String
        let icon: String
    }

    /// 检测当前 iPhone 已安装的地图 App（依赖 Info.plist LSApplicationQueriesSchemes 白名单）
    @MainActor
    static func installedApps() -> [MapAppOption] {
        var list: [MapAppOption] = [
            MapAppOption(id: "apple", title: "Apple 地图", icon: "map.fill")
        ]
        let probes: [(id: String, title: String, scheme: String, icon: String)] = [
            ("amap", "高德地图", "iosamap://", "location.north.circle.fill"),
            ("baidu", "百度地图", "baidumap://", "mappin.and.ellipse"),
            ("qq", "腾讯地图", "qqmap://", "location.circle.fill"),
            ("google", "Google Maps", "comgooglemaps://", "globe.asia.australia.fill"),
        ]
        for p in probes {
            if let url = URL(string: p.scheme), UIApplication.shared.canOpenURL(url) {
                list.append(MapAppOption(id: p.id, title: p.title, icon: p.icon))
            }
        }
        return list
    }

    /// 按用户选择的地图 App 直接调起对应 URL Scheme（传入坐标统一为 GCJ-02；Apple/Google 自动逆解为 WGS-84 防止二次加偏）
    @MainActor
    static func openNavigation(appId: String, coordinate: CLLocationCoordinate2D, destinationName: String) {
        let encodedName = destinationName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "车辆位置"
        let lat = coordinate.latitude
        let lon = coordinate.longitude

        switch appId {
        case "amap":
            // 高德原生支持 GCJ-02 (dev=0)，使用 path 直接拉起高德导航
            let urlStr = "iosamap://path?sourceApplication=ZeehoCoui&dlat=\(lat)&dlon=\(lon)&dname=\(encodedName)&dev=0&t=0"
            if let url = URL(string: urlStr) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                return
            }

        case "baidu":
            // 百度地图支持 coord_type=gcj02 自动转换，无需手算误差
            let urlStr = "baidumap://map/direction?destination=latlng:\(lat),\(lon)|name:\(encodedName)&coord_type=gcj02&mode=riding&src=io.github.lswlc33.zeehocoui.ios"
            if let url = URL(string: urlStr) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                return
            }

        case "qq":
            let urlStr = "qqmap://map/routeplan?type=bike&to=\(encodedName)&tocoord=\(lat),\(lon)&referer=ZeehoCoui"
            if let url = URL(string: urlStr) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                return
            }

        case "google":
            let wgs = ChinaCoordinateTransform.gcj02ToWgs84(coordinate)
            let urlStr = "comgooglemaps://?daddr=\(wgs.latitude),\(wgs.longitude)&directionsmode=driving"
            if let url = URL(string: urlStr) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                return
            }

        default:
            break
        }

        // Apple 地图官方原生 MKMapItem 在中国大陆接收 WGS-84 并自动加偏展示，先逆解回 WGS-84 防止双重偏移
        let appleCoord = ChinaCoordinateTransform.gcj02ToWgs84(coordinate)
        let placemark = MKPlacemark(coordinate: appleCoord)
        let item = MKMapItem(placemark: placemark)
        item.name = destinationName
        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking])
    }
}
