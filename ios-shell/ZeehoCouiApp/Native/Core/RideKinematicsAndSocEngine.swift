import AVFoundation
import Combine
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

    private static var cachedApps: [MapAppOption]?
    private static var cachedAppsAt: Date = .distantPast

    /// 检测当前 iPhone 已安装的地图 App（带 30 秒内存缓存，避免 SwiftUI 重绘期间反复触发 LaunchServices XPC 造成转场掉帧）
    @MainActor
    static func installedApps(forceRefresh: Bool = false) -> [MapAppOption] {
        if !forceRefresh, let cached = cachedApps, Date().timeIntervalSince(cachedAppsAt) < 30 {
            return cached
        }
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
        cachedApps = list
        cachedAppsAt = Date()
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
            let urlStr = "baidumap://map/direction?destination=latlng:\(lat),\(lon)|name:\(encodedName)&coord_type=gcj02&mode=riding&src=io.github.Tam.zeehocoui.ios"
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

// MARK: - Z-Link 同款实时逐路口导航与语音引擎（支持零配置 Apple 地图 + 可选高德 Web 服务 Key 专属电动车路线 + 锁屏后台持续更新）

struct NativeNavPOI: Identifiable, Equatable {
    let id: String
    let name: String
    let address: String
    let district: String
    let latitude: Double
    let longitude: Double
    let distanceMeters: Int?
    let source: String // "amap" | "apple"

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct NativeNavStep: Identifiable, Equatable {
    let id: Int
    let instruction: String
    let roadName: String
    let action: String
    let distanceMeters: Int
    let durationSeconds: Int
    let coordinates: [CLLocationCoordinate2D]

    static func == (lhs: NativeNavStep, rhs: NativeNavStep) -> Bool {
        lhs.id == rhs.id && lhs.instruction == rhs.instruction && lhs.distanceMeters == rhs.distanceMeters
    }

    var turnSymbolName: String {
        let text = action + " " + instruction
        if text.contains("左前") || text.contains("微左") { return "arrow.up.left" }
        if text.contains("右前") || text.contains("微右") { return "arrow.up.right" }
        if text.contains("左转") || text.contains("向左") { return "arrow.turn.up.left" }
        if text.contains("右转") || text.contains("向右") { return "arrow.turn.up.right" }
        if text.contains("掉头") { return "arrow.uturn.down" }
        if text.contains("到达") || text.contains("目的地") { return "flag.checkered" }
        return "arrow.up"
    }

    var castActionCode: String {
        let text = action + " " + instruction
        if text.contains("左前") || text.contains("微左") { return "SLIGHT_LEFT" }
        if text.contains("右前") || text.contains("微右") { return "SLIGHT_RIGHT" }
        if text.contains("左转") || text.contains("向左") { return "LEFT" }
        if text.contains("右转") || text.contains("向右") { return "RIGHT" }
        if text.contains("掉头") { return "UTURN" }
        if text.contains("到达") || text.contains("目的地") { return "ARRIVE" }
        return "STRAIGHT"
    }
}

struct NativeNavRoutePlan: Equatable {
    let engineName: String
    let modeTitle: String
    let destinationName: String
    let destinationCoordinate: CLLocationCoordinate2D
    let totalDistanceMeters: Int
    let totalDurationSeconds: Int
    let steps: [NativeNavStep]
    let fullPolyline: [CLLocationCoordinate2D]

    static func == (lhs: NativeNavRoutePlan, rhs: NativeNavRoutePlan) -> Bool {
        lhs.destinationName == rhs.destinationName
            && lhs.totalDistanceMeters == rhs.totalDistanceMeters
            && lhs.steps.count == rhs.steps.count
            && lhs.engineName == rhs.engineName
    }

    var distanceText: String {
        Self.formatDistance(totalDistanceMeters)
    }

    var durationText: String {
        Self.formatDuration(totalDurationSeconds)
    }

    static func formatDistance(_ meters: Int) -> String {
        if meters >= 1000 {
            return String(format: "%.1f km", Double(meters) / 1000.0)
        }
        return "\(max(0, meters)) m"
    }

    static func formatDuration(_ seconds: Int) -> String {
        let mins = max(1, (seconds + 30) / 60)
        if mins >= 60 {
            return "\(mins / 60) 小时 \(mins % 60) 分"
        }
        return "\(mins) 分钟"
    }
}

@MainActor
final class NativeNavigationManager: NSObject, ObservableObject {
    static let shared = NativeNavigationManager()

    enum MapEnginePreference: String, CaseIterable, Identifiable {
        case amapNative = "amapNative"
        case apple = "apple"

        var id: String { rawValue }

        var shortTitle: String {
            switch self {
            case .amapNative: return "高德原生"
            case .apple: return "Apple 地图"
            }
        }

        var fullTitle: String {
            switch self {
            case .amapNative: return "高德原生 iOS SDK（3D 路况 + 电动车导航）"
            case .apple: return "Apple 地图（免 Key 开箱即用）"
            }
        }
    }

    enum TravelMode: String, CaseIterable, Identifiable {
        case motorcycle = "摩托车"
        case electrobike = "电动自行车"
        case car = "汽车"

        var id: String { rawValue }

        var amapEndpoint: String {
            switch self {
            case .motorcycle: return "https://restapi.amap.com/v5/direction/driving"
            case .electrobike: return "https://restapi.amap.com/v5/direction/electrobike"
            case .car: return "https://restapi.amap.com/v5/direction/driving"
            }
        }

        /// 高德 Web API v5 策略：摩托车 35=不走高速，汽车 32=高德默认推荐（可走高速），电动自行车无需 strategy
        var amapStrategy: String? {
            switch self {
            case .motorcycle: return "35"
            case .electrobike: return nil
            case .car: return "32"
            }
        }

        var amapEngineLabel: String {
            switch self {
            case .motorcycle: return "高德摩托车"
            case .electrobike: return "高德电动自行车"
            case .car: return "高德汽车"
            }
        }

        static func fromSaved(_ raw: String?) -> TravelMode {
            guard let raw else { return .motorcycle }
            if let exact = TravelMode(rawValue: raw) { return exact }
            switch raw {
            case "电动车", "骑行": return .electrobike
            case "驾车": return .car
            default: return .motorcycle
            }
        }
    }

    enum NavMapAppearance: String, CaseIterable, Identifiable {
        case system = "system"
        case light = "light"
        case dark = "dark"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .system: return "跟随系统"
            case .light: return "浅色"
            case .dark: return "深色"
            }
        }
    }

    enum CastRenderStyle: String, CaseIterable, Identifiable {
        case auto = "auto"
        case vector = "vector"

        var id: String { rawValue }

        var shortTitle: String {
            switch self {
            case .auto: return "智能双模"
            case .vector: return "3D 街图"
            }
        }

        var detailTitle: String {
            switch self {
            case .auto: return "智能双模（亮屏原生地图 · 锁屏自动切 3D 透视街图）"
            case .vector: return "全天候 3D 透视街图（纯 CPU 省电 · 亮/锁屏一致）"
            }
        }
    }

    struct ResolutionProfile: Identifiable, Equatable {
        let id: String
        let title: String
        let width: Int
        let height: Int
    }

    static let resolutionProfiles: [ResolutionProfile] = [
        ResolutionProfile(id: "ZEEHO_AE3", title: "AE3 / AE3 Pro 全屏无黑边 (1024×600)", width: 1024, height: 600),
        ResolutionProfile(id: "HD_16_9", title: "标准 720p (1280×720)", width: 1280, height: 720),
        ResolutionProfile(id: "ZEEHO_AE3_WIDE", title: "超宽屏模式 (1600×770)", width: 1600, height: 770),
        ResolutionProfile(id: "ZEEHO_AE4I", title: "AE4i / AE6 (2048×968)", width: 2048, height: 968),
        ResolutionProfile(id: "ZEEHO_SEPLUS", title: "SE+ (800×480)", width: 800, height: 480),
    ]

    // 持久化配置（方案 A + B 双引擎：高德原生 iOS SDK + Apple 地图，以及高德 Web 服务备用 Key）
    @Published var mapEngine: MapEnginePreference {
        didSet {
            UserDefaults.standard.set(mapEngine.rawValue, forKey: Self.mapEngineStorage)
            amapAuthWarning = nil
            pushLiveHudToCastEngine(includeRoute: false)
        }
    }
    @Published var amapIosSdkKey: String {
        didSet {
            let trimmed = amapIosSdkKey.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed, forKey: Self.amapIosKeyStorage)
            amapAuthWarning = nil
            if !trimmed.isEmpty {
                _ = AmapNativeSdkRuntime.ensureConfigured(apiKey: trimmed)
            }
            pushLiveHudToCastEngine(includeRoute: false)
        }
    }
    @Published var showTraffic: Bool {
        didSet { UserDefaults.standard.set(showTraffic, forKey: Self.showTrafficStorage) }
    }
    @Published var amapAuthWarning: String?
    @Published private(set) var liveAmapGuidance: AmapNativeLiveGuidance?

    @Published var amapWebKey: String {
        didSet { UserDefaults.standard.set(amapWebKey.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.amapKeyStorage) }
    }
    @Published var travelMode: TravelMode {
        didSet { UserDefaults.standard.set(travelMode.rawValue, forKey: Self.travelModeStorage) }
    }
    @Published var voiceEnabled: Bool {
        didSet { UserDefaults.standard.set(voiceEnabled, forKey: Self.voiceStorage) }
    }
    @Published var castRenderStyle: CastRenderStyle {
        didSet {
            UserDefaults.standard.set(castRenderStyle.rawValue, forKey: Self.renderStyleStorage)
            pushLiveHudToCastEngine(includeRoute: false)
        }
    }
    @Published var mapAppearance: NavMapAppearance {
        didSet {
            UserDefaults.standard.set(mapAppearance.rawValue, forKey: Self.mapAppearanceStorage)
            pushLiveHudToCastEngine(includeRoute: false)
        }
    }
    @Published var castPerspective3D: Bool {
        didSet {
            UserDefaults.standard.set(castPerspective3D, forKey: Self.perspective3DStorage)
            pushLiveHudToCastEngine(includeRoute: false)
        }
    }
    /// 根据导航外观设置（深色 / 浅色 / 跟随系统）实时解析是否使用深色底图
    var effectiveDarkMap: Bool {
        switch mapAppearance {
        case .dark: return true
        case .light: return false
        case .system:
            let style = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?.windows.first?.traitCollection.userInterfaceStyle
                ?? UITraitCollection.current.userInterfaceStyle
            return style == .dark
        }
    }

    func isDarkMap(systemIsDark: Bool) -> Bool {
        switch mapAppearance {
        case .dark: return true
        case .light: return false
        case .system: return systemIsDark
        }
    }
    @Published var castHeadingMode: String {
        didSet {
            UserDefaults.standard.set(castHeadingMode, forKey: Self.headingModeStorage)
            pushLiveHudToCastEngine(includeRoute: false)
        }
    }
    @Published var castResolutionId: String {
        didSet { UserDefaults.standard.set(castResolutionId, forKey: Self.resIdStorage) }
    }
    @Published var castOverviewMode: Bool = false {
        didSet { pushLiveHudToCastEngine(includeRoute: false) }
    }

    // 实时位置、路线与导航状态
    @Published private(set) var currentGcjCoord: CLLocationCoordinate2D?
    @Published private(set) var currentSpeedKph: Double = 0
    @Published private(set) var currentHeading: Double = 0
    @Published private(set) var locationStatusText = "等待获取 GPS 定位"

    @Published private(set) var searchResults: [NativeNavPOI] = []
    @Published private(set) var isSearching = false
    @Published private(set) var isRouting = false
    @Published private(set) var routeError: String?

    @Published private(set) var activePlan: NativeNavRoutePlan?
    @Published private(set) var selectedPOI: NativeNavPOI?
    @Published private(set) var isNavigating = false
    @Published private(set) var activeStepIndex = 0
    @Published private(set) var distanceToNextTurnMeters: Int = 0
    @Published private(set) var remainingDistanceMeters: Int = 0
    @Published private(set) var remainingDurationSeconds: Int = 0
    @Published private(set) var lastUpdateClockText: String = ""

    private static let mapEngineStorage = "zeehocoui.native.nav_map_engine.v1"
    private static let amapIosKeyStorage = "zeehocoui.native.amap_ios_sdk_key.v1"
    private static let showTrafficStorage = "zeehocoui.native.nav_show_traffic.v1"
    private static let amapKeyStorage = "zeehocoui.native.amap_web_key.v1"
    private static let travelModeStorage = "zeehocoui.native.nav_travel_mode.v1"
    private static let voiceStorage = "zeehocoui.native.nav_voice.v1"
    private static let renderStyleStorage = "zeehocoui.native.cast_render_style.v1"
    private static let darkMapStorage = "zeehocoui.native.cast_dark_map.v1"
    private static let mapAppearanceStorage = "zeehocoui.native.nav_map_appearance.v1"
    private static let perspective3DStorage = "zeehocoui.native.cast_perspective_3d.v1"
    private static let headingModeStorage = "zeehocoui.native.cast_heading_mode.v1"
    private static let resIdStorage = "zeehocoui.native.cast_res_id.v1"

    private let locationManager = CLLocationManager()
    private let speechSynthesizer = AVSpeechSynthesizer()
    private let navKeepAlive = BackgroundKeepAlive()
    private var lastSpokenStepIndex = -1
    private var preAnnouncedStepIndex = -1
    private var lastRerouteAt: Date = .distantPast
    private var lastCastPushAt: Date = .distantPast

    private static let hhmmFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    private static let hhmmssFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private override init() {
        let savedIosKey = UserDefaults.standard.string(forKey: Self.amapIosKeyStorage) ?? ""
        self.amapIosSdkKey = savedIosKey
        let savedEngineRaw = UserDefaults.standard.string(forKey: Self.mapEngineStorage)
        if let savedEngineRaw, let parsed = MapEnginePreference(rawValue: savedEngineRaw) {
            self.mapEngine = parsed
        } else {
            self.mapEngine = (AmapNativeSdkRuntime.isCompiledWithSdk && !savedIosKey.isEmpty) ? .amapNative : .apple
        }
        self.showTraffic = UserDefaults.standard.object(forKey: Self.showTrafficStorage) as? Bool ?? true
        self.amapWebKey = UserDefaults.standard.string(forKey: Self.amapKeyStorage) ?? ""
        self.travelMode = TravelMode.fromSaved(UserDefaults.standard.string(forKey: Self.travelModeStorage))
        self.voiceEnabled = UserDefaults.standard.object(forKey: Self.voiceStorage) as? Bool ?? true
        let savedStyle = UserDefaults.standard.string(forKey: Self.renderStyleStorage) ?? CastRenderStyle.auto.rawValue
        self.castRenderStyle = CastRenderStyle(rawValue: savedStyle) ?? .auto
        if let savedAppRaw = UserDefaults.standard.string(forKey: Self.mapAppearanceStorage),
           let parsedApp = NavMapAppearance(rawValue: savedAppRaw) {
            self.mapAppearance = parsedApp
        } else if UserDefaults.standard.object(forKey: Self.darkMapStorage) != nil {
            self.mapAppearance = UserDefaults.standard.bool(forKey: Self.darkMapStorage) ? .dark : .light
        } else {
            self.mapAppearance = .system
        }
        self.castPerspective3D = UserDefaults.standard.object(forKey: Self.perspective3DStorage) as? Bool ?? true
        self.castHeadingMode = UserDefaults.standard.string(forKey: Self.headingModeStorage) ?? "Route"
        let savedResId = UserDefaults.standard.string(forKey: Self.resIdStorage) ?? "ZEEHO_AE3"
        self.castResolutionId = (savedResId == "ZEEHO_AE5I") ? "ZEEHO_AE3" : savedResId
        super.init()

        if !savedIosKey.isEmpty {
            _ = AmapNativeSdkRuntime.ensureConfigured(apiKey: savedIosKey)
        }

        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
        locationManager.distanceFilter = 3
        let hasBgLocation = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true
        locationManager.allowsBackgroundLocationUpdates = hasBgLocation
        locationManager.showsBackgroundLocationIndicator = hasBgLocation
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    var hasAmapKey: Bool {
        !amapWebKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasAmapIosKey: Bool {
        !amapIosSdkKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isAmapNativeReady: Bool {
        AmapNativeSdkRuntime.isCompiledWithSdk && hasAmapIosKey
    }

    var useAmapNativeMapView: Bool {
        mapEngine == .amapNative && isAmapNativeReady
    }

    var engineBadgeText: String {
        if useAmapNativeMapView {
            return "高德原生 · \(travelMode.rawValue)"
        }
        return hasAmapKey ? travelMode.amapEngineLabel : "Apple 地图（免 Key）"
    }

    var currentStep: NativeNavStep? {
        guard let plan = activePlan, activeStepIndex < plan.steps.count else { return nil }
        return plan.steps[activeStepIndex]
    }

    var nextStep: NativeNavStep? {
        guard let plan = activePlan, activeStepIndex + 1 < plan.steps.count else { return nil }
        return plan.steps[activeStepIndex + 1]
    }

    var etaClockText: String {
        let secs = max(60, remainingDurationSeconds)
        let etaDate = Date().addingTimeInterval(TimeInterval(secs))
        return Self.hhmmFormatter.string(from: etaDate)
    }

    /// 融合车速：优先使用蓝牙直连车机实时车速，否则使用 GPS 速度并叠加后轮胎径修正系数
    var effectiveDisplaySpeedKph: Double {
        let ble = ZeehoBleVehicleManager.shared
        if ble.isConnected && ble.effectiveGaugeSpeedKph > 0 {
            return Double(ble.effectiveGaugeSpeedKph)
        }
        return max(0, currentSpeedKph * NativeAppState.shared.rearTireSpec.factor)
    }

    func startLocationUpdates() {
        let auth = locationManager.authorizationStatus
        if auth == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        if auth == .authorizedWhenInUse || auth == .authorizedAlways {
            locationManager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                locationManager.startUpdatingHeading()
            }
        }
    }

    func stopLocationUpdatesIfIdle() {
        if !isNavigating && !NativeScreenCastDelegate.shared.isNavigationCastRunning() {
            locationManager.stopUpdatingLocation()
            locationManager.stopUpdatingHeading()
        }
    }

    // MARK: - 双引擎 POI 搜索（有高德 Key 走高德 v3，无 Key 自动走 Apple MapKit）

    func searchPOI(keyword: String, fallbackOrigin: CLLocationCoordinate2D? = nil) async {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else {
            searchResults = []
            return
        }
        isSearching = true
        routeError = nil
        defer { isSearching = false }

        if useAmapNativeMapView {
            let nativeRes = await AmapNativeSearchService.shared.searchPOI(
                keyword: kw,
                apiKey: amapIosSdkKey,
                near: currentGcjCoord ?? fallbackOrigin
            )
            switch nativeRes {
            case .success(let list) where !list.isEmpty:
                amapAuthWarning = nil
                searchResults = list
                return
            case .failure(let err):
                amapAuthWarning = "高德原生搜索异常（\(err.localizedDescription)），已自动回退备用引擎"
            default:
                break
            }
        }

        if hasAmapKey {
            let amapSuccess = await searchAmapPOI(keyword: kw, fallbackOrigin: fallbackOrigin)
            if amapSuccess { return }
            // 若高德 Key 异常，仍自动回退 Apple 搜索保证用户随时可用
        }
        await searchApplePOI(keyword: kw, fallbackOrigin: fallbackOrigin)
    }

    private func searchAmapPOI(keyword: String, fallbackOrigin: CLLocationCoordinate2D?) async -> Bool {
        var comps = URLComponents(string: "https://restapi.amap.com/v3/place/text")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "key", value: amapWebKey.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "keywords", value: keyword),
            URLQueryItem(name: "offset", value: "15"),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "extensions", value: "base"),
        ]
        if let loc = currentGcjCoord ?? fallbackOrigin {
            items.append(URLQueryItem(name: "location", value: String(format: "%.6f,%.6f", loc.longitude, loc.latitude)))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return false }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            guard Self.strVal(json["status"]) == "1" else {
                routeError = "高德接口提示：\(Self.strVal(json["info"]) ?? "请核对高德 Web 服务 Key")（已自动回退 Apple 搜索）"
                return false
            }
            let pois = json["pois"] as? [[String: Any]] ?? []
            let ref = currentGcjCoord ?? fallbackOrigin
            searchResults = pois.compactMap { row in
                guard let locStr = Self.strVal(row["location"]) else { return nil }
                let parts = locStr.split(separator: ",")
                guard parts.count == 2, let lon = Double(parts[0]), let lat = Double(parts[1]) else { return nil }
                let id = Self.strVal(row["id"]) ?? UUID().uuidString
                let name = Self.strVal(row["name"]) ?? keyword
                let addr = Self.strVal(row["address"]) ?? ""
                let dist = Self.strVal(row["adname"]) ?? Self.strVal(row["cityname"]) ?? ""
                let dMeters: Int? = ref.map { origin in
                    Int(CLLocation(latitude: origin.latitude, longitude: origin.longitude)
                        .distance(from: CLLocation(latitude: lat, longitude: lon)))
                }
                return NativeNavPOI(id: id, name: name, address: addr, district: dist, latitude: lat, longitude: lon, distanceMeters: dMeters, source: "amap")
            }
            return true
        } catch {
            routeError = "高德搜索网络异常：\(error.localizedDescription)"
            return false
        }
    }

    private func searchApplePOI(keyword: String, fallbackOrigin: CLLocationCoordinate2D?) async {
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = keyword
        let ref = currentGcjCoord ?? fallbackOrigin
        if let ref {
            req.region = MKCoordinateRegion(center: ref, span: MKCoordinateSpan(latitudeDelta: 0.25, longitudeDelta: 0.25))
        }
        let result: ([MKMapItem], Error?) = await withCheckedContinuation { cont in
            MKLocalSearch(request: req).start { resp, err in
                cont.resume(returning: (resp?.mapItems ?? [], err))
            }
        }
        let items = result.0
        if items.isEmpty, let err = result.1 {
            routeError = "地点搜索失败：\(err.localizedDescription)"
        }
        searchResults = items.prefix(12).enumerated().map { idx, item in
            let coord = item.placemark.coordinate
            let dMeters: Int? = ref.map { origin in
                Int(CLLocation(latitude: origin.latitude, longitude: origin.longitude)
                    .distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude)))
            }
            return NativeNavPOI(
                id: "apple-\(idx)-\(coord.latitude)-\(coord.longitude)",
                name: item.name ?? keyword,
                address: item.placemark.title ?? "",
                district: item.placemark.subLocality ?? item.placemark.locality ?? "",
                latitude: coord.latitude,
                longitude: coord.longitude,
                distanceMeters: dMeters,
                source: "apple"
            )
        }
    }

    // MARK: - 双引擎路线规划（高德电动车 v5 / Apple MKDirections）

    func planRoute(to destination: NativeNavPOI, fallbackOrigin: CLLocationCoordinate2D? = nil) async {
        guard let origin = currentGcjCoord ?? fallbackOrigin else {
            routeError = "尚未获取到当前 GPS 位置，请确认已允许定位权限"
            startLocationUpdates()
            return
        }
        isRouting = true
        routeError = nil
        selectedPOI = destination
        searchResults = []
        defer { isRouting = false }

        if useAmapNativeMapView {
            let naviRes = await AmapNativeNaviService.shared.planRoute(
                mode: travelMode,
                origin: origin,
                destination: destination,
                apiKey: amapIosSdkKey
            )
            switch naviRes {
            case .success(let plan):
                amapAuthWarning = nil
                applyNewPlan(plan)
                if NativeScreenCastDelegate.shared.isNavigationCastRunning() {
                    pushLiveHudToCastEngine(includeRoute: true)
                }
                return
            case .failure(let naviErr):
                let searchRes = await AmapNativeSearchService.shared.searchRouteFallback(
                    mode: travelMode,
                    origin: origin,
                    destination: destination,
                    apiKey: amapIosSdkKey
                )
                if case .success(let fallbackPlan) = searchRes {
                    amapAuthWarning = nil
                    applyNewPlan(fallbackPlan)
                    if NativeScreenCastDelegate.shared.isNavigationCastRunning() {
                        pushLiveHudToCastEngine(includeRoute: true)
                    }
                    return
                }
                amapAuthWarning = "高德原生算路失败（\(naviErr.localizedDescription)），已自动回退备用引擎"
            }
        }

        if hasAmapKey {
            let ok = await planAmapRoute(origin: origin, destination: destination)
            if ok {
                if NativeScreenCastDelegate.shared.isNavigationCastRunning() {
                    pushLiveHudToCastEngine(includeRoute: true)
                }
                return
            }
        }

        await planAppleRoute(origin: origin, destination: destination)
        if activePlan != nil && NativeScreenCastDelegate.shared.isNavigationCastRunning() {
            pushLiveHudToCastEngine(includeRoute: true)
        }
    }

    private func planAmapRoute(origin: CLLocationCoordinate2D, destination: NativeNavPOI) async -> Bool {
        var comps = URLComponents(string: travelMode.amapEndpoint)
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "key", value: amapWebKey.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "origin", value: String(format: "%.6f,%.6f", origin.longitude, origin.latitude)),
            URLQueryItem(name: "destination", value: String(format: "%.6f,%.6f", destination.longitude, destination.latitude)),
            URLQueryItem(name: "show_fields", value: "polyline,cost,navi"),
        ]
        if let strat = travelMode.amapStrategy {
            queryItems.append(URLQueryItem(name: "strategy", value: strat))
        }
        comps?.queryItems = queryItems
        guard let url = comps?.url else { return false }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            guard Self.strVal(json["status"]) == "1",
                  let route = json["route"] as? [String: Any],
                  let paths = route["paths"] as? [[String: Any]],
                  let firstPath = paths.first else {
                routeError = "高德路线规划失败：\(Self.strVal(json["info"]) ?? "无可用路径")（已自动切换 Apple 路线）"
                return false
            }

            let totalDist = Self.intVal(firstPath["distance"]) ?? 0
            let costObj = firstPath["cost"] as? [String: Any]
            let totalDur = Self.intVal(costObj?["duration"] ?? firstPath["duration"]) ?? max(60, totalDist / 6)
            let rawSteps = firstPath["steps"] as? [[String: Any]] ?? []

            var steps: [NativeNavStep] = []
            var allCoords: [CLLocationCoordinate2D] = []

            for (idx, row) in rawSteps.enumerated() {
                let instruction = Self.strVal(row["instruction"]) ?? "沿当前道路行驶"
                let road = Self.strVal(row["road_name"] ?? row["road"]) ?? ""
                let dist = Self.intVal(row["step_distance"] ?? row["distance"]) ?? 0
                let stepCost = row["cost"] as? [String: Any]
                let dur = Self.intVal(stepCost?["duration"] ?? row["duration"]) ?? max(10, dist / 6)
                let navi = row["navi"] as? [String: Any]
                let action = Self.strVal(navi?["action"] ?? row["action"]) ?? Self.inferAction(from: instruction)
                let polyStr = Self.strVal(row["polyline"] ?? navi?["polyline"]) ?? ""
                let coords = Self.parseAmapPolyline(polyStr)
                allCoords.append(contentsOf: coords)

                steps.append(NativeNavStep(
                    id: idx,
                    instruction: instruction,
                    roadName: road,
                    action: action,
                    distanceMeters: dist,
                    durationSeconds: dur,
                    coordinates: coords
                ))
            }

            if allCoords.count < 2 {
                allCoords = [origin, destination.coordinate]
            }

            let plan = NativeNavRoutePlan(
                engineName: travelMode.amapEngineLabel,
                modeTitle: travelMode.rawValue,
                destinationName: destination.name,
                destinationCoordinate: destination.coordinate,
                totalDistanceMeters: totalDist,
                totalDurationSeconds: totalDur,
                steps: steps,
                fullPolyline: allCoords
            )
            applyNewPlan(plan)
            DiagnosticsStore.log("NAVI", "高德规划成功（\(travelMode.rawValue)）：→ \(destination.name) \(plan.distanceText) / \(plan.durationText)", level: .ok)
            return true
        } catch {
            routeError = "高德路径规划异常：\(error.localizedDescription)"
            return false
        }
    }

    private func planAppleRoute(origin: CLLocationCoordinate2D, destination: NativeNavPOI) async {
        let req = MKDirections.Request()
        req.source = (currentGcjCoord != nil)
            ? MKMapItem.forCurrentLocation()
            : MKMapItem(placemark: MKPlacemark(coordinate: origin))
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination.coordinate))
        switch travelMode {
        case .motorcycle:
            req.transportType = .automobile
            req.highwayPreference = .avoid
            req.tollPreference = .avoid
        case .electrobike:
            req.transportType = .walking
        case .car:
            req.transportType = .automobile
            req.highwayPreference = .any
            req.tollPreference = .any
        }

        let result: (MKRoute?, Error?) = await withCheckedContinuation { cont in
            MKDirections(request: req).calculate { resp, err in
                cont.resume(returning: (resp?.routes.first, err))
            }
        }
        guard let route = result.0 else {
            routeError = "路线规划失败：\(result.1?.localizedDescription ?? "未找到可用路线")"
            return
        }

        let fullCoords = Self.extractCoordinates(from: route.polyline)
        let totalDist = Int(route.distance.rounded())
        let rawDur = max(60, Int(route.expectedTravelTime.rounded()))
        // Apple 地图在电动自行车下基于步行路网时，按电动自行车均速 (~20 km/h) 校准 ETA
        let totalDur: Int = (travelMode == .electrobike && totalDist > 0)
            ? max(60, Int((Double(totalDist) / 5.6).rounded()))
            : rawDur

        var steps: [NativeNavStep] = []
        let filteredSteps = route.steps.filter { !$0.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.distance > 0 }
        for (idx, step) in filteredSteps.enumerated() {
            let instr = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "沿当前道路继续行驶"
                : step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            let sCoords = Self.extractCoordinates(from: step.polyline)
            let distM = Int(step.distance.rounded())
            let durS = totalDist > 0 ? max(5, Int(Double(totalDur) * (step.distance / Double(totalDist)))) : 30
            steps.append(NativeNavStep(
                id: idx,
                instruction: instr,
                roadName: Self.inferRoadName(from: instr),
                action: Self.inferAction(from: instr),
                distanceMeters: distM,
                durationSeconds: durS,
                coordinates: sCoords
            ))
        }
        if steps.isEmpty {
            steps.append(NativeNavStep(
                id: 0,
                instruction: "沿规划路线前往\(destination.name)",
                roadName: "",
                action: "直行",
                distanceMeters: totalDist,
                durationSeconds: totalDur,
                coordinates: fullCoords
            ))
        }

        let plan = NativeNavRoutePlan(
            engineName: "Apple 地图",
            modeTitle: travelMode.rawValue,
            destinationName: destination.name,
            destinationCoordinate: destination.coordinate,
            totalDistanceMeters: totalDist,
            totalDurationSeconds: totalDur,
            steps: steps,
            fullPolyline: fullCoords.count >= 2 ? fullCoords : [origin, destination.coordinate]
        )
        applyNewPlan(plan)
        DiagnosticsStore.log("NAVI", "Apple 路线规划成功：→ \(destination.name) \(plan.distanceText) / \(plan.durationText)", level: .ok)
    }

    private func applyNewPlan(_ plan: NativeNavRoutePlan) {
        activePlan = plan
        activeStepIndex = 0
        remainingDistanceMeters = plan.totalDistanceMeters
        remainingDurationSeconds = plan.totalDurationSeconds
        distanceToNextTurnMeters = plan.steps.first?.distanceMeters ?? plan.totalDistanceMeters
    }

    // MARK: - 启动 / 停止语音导航与仪表投屏联动

    func startNavigation() {
        guard let plan = activePlan, !plan.steps.isEmpty else { return }
        isNavigating = true
        activeStepIndex = 0
        lastSpokenStepIndex = -1
        preAnnouncedStepIndex = -1
        liveAmapGuidance = nil
        _ = navKeepAlive.start()
        startLocationUpdates()
        if useAmapNativeMapView && plan.engineName.contains("高德原生") {
            let naviSvc = AmapNativeNaviService.shared
            naviSvc.onLiveGuidance = { [weak self] guidance in
                guard let self, self.isNavigating else { return }
                self.liveAmapGuidance = guidance
                self.distanceToNextTurnMeters = guidance.segmentRemainMeters
                if guidance.routeRemainMeters > 0 {
                    self.remainingDistanceMeters = guidance.routeRemainMeters
                }
                if guidance.routeRemainSeconds > 0 {
                    self.remainingDurationSeconds = guidance.routeRemainSeconds
                }
                self.pushLiveHudToCastEngine(includeRoute: false)
            }
            naviSvc.onSpeak = { [weak self] text in
                self?.speak(text)
            }
            naviSvc.onArrived = { [weak self] in
                guard let self, self.isNavigating else { return }
                self.speak("已到达目的地\(plan.destinationName)，本次导航结束")
                self.stopNavigation()
            }
            naviSvc.startGPSNavi()
        }
        speak("开始前往\(plan.destinationName)，全程\(plan.distanceText)，预计\(plan.durationText)。\(plan.steps[0].instruction)")
        lastSpokenStepIndex = 0
        pushLiveHudToCastEngine(includeRoute: true)
    }

    func stopNavigation() {
        isNavigating = false
        liveAmapGuidance = nil
        AmapNativeNaviService.shared.stopNavi()
        speechSynthesizer.stopSpeaking(at: .immediate)
        navKeepAlive.stop()
        stopLocationUpdatesIfIdle()
        pushLiveHudToCastEngine(includeRoute: false)
    }

    func clearRoute() {
        stopNavigation()
        activePlan = nil
        selectedPOI = nil
        activeStepIndex = 0
        remainingDistanceMeters = 0
        remainingDurationSeconds = 0
        distanceToNextTurnMeters = 0
        if NativeScreenCastDelegate.shared.isNavigationCastRunning() {
            let payload: [String: Any] = [
                "cruise": true,
                "clearDestination": true,
                "guidanceTitle": "自由巡航模式",
                "guidanceDistance": "",
                "roadName": "",
                "remainingText": "",
                "tripTitle": "实时巡航",
                "tripDetail": "",
                "action": "STRAIGHT",
                "turnSymbol": "arrow.up",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                NativeScreenCastDelegate.shared.updateNavigationHud(argsJson: json)
            }
        }
    }

    /// 一键启动离屏仪表投屏（自动带上当前路线、实时车速/SOC/软件估算续航与锁屏保活模式）
    @discardableResult
    func startDashboardCast(fallbackOrigin: CLLocationCoordinate2D?) -> Bool {
        guard let orig = currentGcjCoord ?? fallbackOrigin else {
            startLocationUpdates()
            return false
        }
        let prof = Self.resolutionProfiles.first(where: { $0.id == castResolutionId }) ?? Self.resolutionProfiles[0]
        let cruiseOnly = (activePlan == nil)
        var payload = buildCommonTelemetryPayload(origin: orig)
        payload["width"] = prof.width
        payload["height"] = prof.height
        payload["dark"] = effectiveDarkMap
        payload["perspective3D"] = castPerspective3D
        payload["cruise"] = cruiseOnly
        payload["overview"] = castOverviewMode
        payload["renderStyle"] = castRenderStyle.rawValue
        payload["mapEngine"] = useAmapNativeMapView ? "amap" : "apple"
        payload["headingMode"] = castHeadingMode
        payload["heading"] = currentHeading

        if let plan = activePlan {
            payload["destination"] = ["lat": plan.destinationCoordinate.latitude, "lon": plan.destinationCoordinate.longitude]
            payload["route"] = Self.downsamplePolylineForCast(plan.fullPolyline).map { ["lat": $0.latitude, "lon": $0.longitude] }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return false }
        let ok = NativeScreenCastDelegate.shared.startNavigationCast(argsJson: json)
        if ok {
            startLocationUpdates()
        }
        return ok
    }

    func stopDashboardCast() {
        _ = NativeScreenCastDelegate.shared.stopNavigationCast()
        stopLocationUpdatesIfIdle()
    }

    /// 将当前实时 GPS、转向引导、车速、电量、软件续航与 BMS 电压功率同步到离屏推流引擎（锁屏后同样持续触发！）
    func pushLiveHudToCastEngine(includeRoute: Bool = false) {
        guard NativeScreenCastDelegate.shared.isNavigationCastRunning() else { return }
        let now = Date()
        if !includeRoute && now.timeIntervalSince(lastCastPushAt) < 0.45 { return }
        lastCastPushAt = now

        var payload = buildCommonTelemetryPayload(origin: currentGcjCoord)
        payload["dark"] = effectiveDarkMap
        payload["perspective3D"] = castPerspective3D
        payload["overview"] = castOverviewMode
        payload["renderStyle"] = castRenderStyle.rawValue
        payload["mapEngine"] = useAmapNativeMapView ? "amap" : "apple"
        payload["headingMode"] = castHeadingMode
        payload["heading"] = currentHeading
        payload["cruise"] = (activePlan == nil)

        if includeRoute, let plan = activePlan {
            payload["destination"] = ["lat": plan.destinationCoordinate.latitude, "lon": plan.destinationCoordinate.longitude]
            payload["route"] = Self.downsamplePolylineForCast(plan.fullPolyline).map { ["lat": $0.latitude, "lon": $0.longitude] }
        }

        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let json = String(data: data, encoding: .utf8) {
            NativeScreenCastDelegate.shared.updateNavigationHud(argsJson: json)
        }
    }

    private func buildCommonTelemetryPayload(origin: CLLocationCoordinate2D?) -> [String: Any] {
        let app = NativeAppState.shared
        let bms = ExternalBmsManager.shared.isConnected ? ExternalBmsManager.shared.reading : nil
        let vName = app.selectedVehicle?.name ?? "AE3 Pro"
        let soc = app.displaySocPercent
        let rangeKm = app.displayRangeKm
        let speedKph = effectiveDisplaySpeedKph

        var payload: [String: Any] = [
            "vehicleName": vName,
            "socText": "\(soc)%",
            "rangeText": rangeKm > 0 ? String(format: "%.0f km", rangeKm) : "-- km",
            "speedText": String(Int(speedKph.rounded())),
            "voltageText": bms.map { String(format: "%.1fV", $0.voltageV) } ?? (app.selectedVehicle?.voltage.map { String(format: "%.1fV", $0) } ?? ""),
            "powerText": bms.map { "\(abs($0.powerW))W" } ?? "",
        ]
        if let origin {
            payload["origin"] = ["lat": origin.latitude, "lon": origin.longitude]
        }

        if let plan = activePlan {
            let step = currentStep ?? plan.steps.first
            let nextDistText = NativeNavRoutePlan.formatDistance(distanceToNextTurnMeters)
            let remainStr = "剩 \(NativeNavRoutePlan.formatDistance(remainingDistanceMeters)) · \(etaClockText) 到达"
            if let liveG = liveAmapGuidance {
                let liveInstr = liveG.nextRoadName.isEmpty
                    ? "\(liveG.actionLabel)，距离 \(nextDistText)"
                    : "\(liveG.actionLabel)进入\(liveG.nextRoadName)"
                payload["action"] = Self.inferAction(from: liveG.actionLabel)
                payload["turnSymbol"] = liveG.iconSymbol
                payload["guidanceDistance"] = nextDistText
                payload["guidanceTitle"] = liveInstr
                payload["roadName"] = liveG.nextRoadName
            } else {
                payload["action"] = step?.castActionCode ?? "STRAIGHT"
                payload["turnSymbol"] = step?.turnSymbolName ?? "arrow.up"
                payload["guidanceDistance"] = nextDistText
                payload["guidanceTitle"] = step?.instruction ?? "沿规划路线行驶"
                payload["roadName"] = step?.roadName ?? ""
            }
            payload["remainingText"] = remainStr
            payload["tripTitle"] = plan.destinationName
            payload["tripDetail"] = "\(plan.engineName) · \(plan.distanceText)"
        } else {
            payload["action"] = "STRAIGHT"
            payload["turnSymbol"] = "arrow.up"
            payload["guidanceDistance"] = ""
            payload["guidanceTitle"] = "自由巡航模式"
            payload["roadName"] = ""
            payload["remainingText"] = ""
            payload["tripTitle"] = "实时巡航"
            payload["tripDetail"] = ""
        }
        return payload
    }

    // MARK: - 实时步进、到达检测、偏航自动重算与中文语音播报

    private func updateNavigationProgress(gcjCoord: CLLocationCoordinate2D) {
        guard isNavigating, let plan = activePlan, !plan.steps.isEmpty else { return }
        let userLoc = CLLocation(latitude: gcjCoord.latitude, longitude: gcjCoord.longitude)

        // 1) 到达终点判定（35m 内）
        if let endCoord = plan.fullPolyline.last {
            let endDist = userLoc.distance(from: CLLocation(latitude: endCoord.latitude, longitude: endCoord.longitude))
            if endDist < 35 {
                distanceToNextTurnMeters = 0
                remainingDistanceMeters = 0
                remainingDurationSeconds = 0
                speak("已到达目的地\(plan.destinationName)，本次导航结束")
                stopNavigation()
                return
            }
        }

        // 2) 在当前步进前后窗口查找最近轨迹点，防止 GPS 漂移回跳
        var bestStep = activeStepIndex
        var minDist = Double.greatestFiniteMagnitude
        let searchEnd = min(plan.steps.count - 1, activeStepIndex + 3)
        if activeStepIndex <= searchEnd {
            for idx in activeStepIndex...searchEnd {
                let coords = plan.steps[idx].coordinates
                if coords.isEmpty { continue }
                for pt in coords {
                    let d = userLoc.distance(from: CLLocation(latitude: pt.latitude, longitude: pt.longitude))
                    if d < minDist {
                        minDist = d
                        bestStep = idx
                    }
                }
            }
        }

        // 3) 偏航检测：距离路线超过 80m 且冷却 > 12s，自动重算并推送新路线至仪表
        if minDist.isFinite && minDist > 80,
           let dest = selectedPOI,
           Date().timeIntervalSince(lastRerouteAt) > 12 {
            lastRerouteAt = Date()
            speak("您已偏航，正在重新为您规划路线")
            Task { @MainActor in
                await self.planRoute(to: dest)
                if self.activePlan != nil {
                    self.activeStepIndex = 0
                    self.lastSpokenStepIndex = 0
                    self.preAnnouncedStepIndex = -1
                    self.pushLiveHudToCastEngine(includeRoute: true)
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
        let tailRemainDist = plan.steps.dropFirst(activeStepIndex + 1).reduce(0) { $0 + $1.distanceMeters }
        remainingDistanceMeters = max(0, distanceToNextTurnMeters + tailRemainDist)

        let tailRemainDur = plan.steps.dropFirst(activeStepIndex + 1).reduce(0) { $0 + $1.durationSeconds }
        let stepRatio = step.distanceMeters > 0 ? min(1.0, Double(distanceToNextTurnMeters) / Double(step.distanceMeters)) : 0
        remainingDurationSeconds = max(30, Int(Double(step.durationSeconds) * stepRatio) + tailRemainDur)

        // 4) 切换路口立即播报；长路段临近 120m 再预告下一转弯
        if activeStepIndex != lastSpokenStepIndex {
            lastSpokenStepIndex = activeStepIndex
            speak(step.instruction)
        } else if step.distanceMeters >= 240,
                  distanceToNextTurnMeters <= 120,
                  distanceToNextTurnMeters >= 25,
                  preAnnouncedStepIndex != activeStepIndex,
                  let upcoming = nextStep {
            preAnnouncedStepIndex = activeStepIndex
            speak("前方\(distanceToNextTurnMeters)米，\(upcoming.instruction)")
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

    // MARK: - 解析辅助工具

    private static func strVal(_ raw: Any?) -> String? {
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return nil
    }

    private static func intVal(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) ?? Int(Double(s) ?? -1) }
        return nil
    }

    /// 对超长导航路线做等距抽稀（上限 480 点），确保离屏矢量推流 JSON 序列化与 CoreGraphics 绘制极速且内存平稳
    private static func downsamplePolylineForCast(_ coords: [CLLocationCoordinate2D], maxCount: Int = 480) -> [CLLocationCoordinate2D] {
        guard coords.count > maxCount, maxCount >= 2 else { return coords }
        var out: [CLLocationCoordinate2D] = []
        out.reserveCapacity(maxCount)
        let step = Double(coords.count - 1) / Double(maxCount - 1)
        for i in 0..<maxCount {
            let idx = min(coords.count - 1, Int((Double(i) * step).rounded()))
            out.append(coords[idx])
        }
        return out
    }

    private static func parseAmapPolyline(_ raw: String) -> [CLLocationCoordinate2D] {
        guard !raw.isEmpty else { return [] }
        return raw.split(separator: ";").compactMap { pair in
            let parts = pair.split(separator: ",")
            guard parts.count == 2, let lon = Double(parts[0]), let lat = Double(parts[1]) else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
    }

    private static func extractCoordinates(from polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        let count = polyline.pointCount
        guard count > 0 else { return [] }
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
        return coords.filter { CLLocationCoordinate2DIsValid($0) }
    }

    private static func inferAction(from instruction: String) -> String {
        if instruction.contains("左前") || instruction.contains("微左") { return "向左前方行驶" }
        if instruction.contains("右前") || instruction.contains("微右") { return "向右前方行驶" }
        if instruction.contains("左转") || instruction.contains("向左") { return "左转" }
        if instruction.contains("右转") || instruction.contains("向右") { return "右转" }
        if instruction.contains("掉头") { return "掉头" }
        if instruction.contains("到达") || instruction.contains("目的地") { return "到达目的地" }
        return "直行"
    }

    private static func inferRoadName(from instruction: String) -> String {
        let markers = ["进入", "沿", "转入"]
        for marker in markers {
            if let range = instruction.range(of: marker) {
                let tail = String(instruction[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ，。、,.;"))
                let clipped = tail.split(whereSeparator: { " ，。,;(".contains($0) }).first.map(String.init) ?? tail
                if !clipped.isEmpty && clipped.count <= 18 {
                    return clipped
                }
            }
        }
        return ""
    }
}

extension NativeNavigationManager: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let auth = manager.authorizationStatus
        if auth == .authorizedWhenInUse || auth == .authorizedAlways {
            manager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                manager.startUpdatingHeading()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 150 else { return }
        let gcj = ChinaCoordinateTransform.wgs84ToGcj02(loc.coordinate)
        let speedKph = loc.speed >= 0 ? loc.speed * 3.6 : 0
        let course = loc.course >= 0 ? loc.course : -1
        Task { @MainActor in
            self.currentGcjCoord = gcj
            self.currentSpeedKph = speedKph
            if course >= 0 && speedKph >= 3.0 {
                self.currentHeading = course
            }
            self.lastUpdateClockText = Self.hhmmssFormatter.string(from: Date())
            self.locationStatusText = String(format: "GPS 正常 · %.0f km/h", self.effectiveDisplaySpeedKph)
            self.updateNavigationProgress(gcjCoord: gcj)
            self.pushLiveHudToCastEngine(includeRoute: false)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let raw = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        guard raw.isFinite, raw >= 0 else { return }
        Task { @MainActor in
            if self.currentSpeedKph < 3.0 {
                self.currentHeading = raw
            }
            if self.castHeadingMode == "Phone" && NativeScreenCastDelegate.shared.isNavigationCastRunning() {
                self.pushLiveHudToCastEngine(includeRoute: false)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.locationStatusText = "定位暂不可用：\(error.localizedDescription)"
        }
    }
}
