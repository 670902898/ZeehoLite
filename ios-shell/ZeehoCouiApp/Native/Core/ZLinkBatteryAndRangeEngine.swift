import Foundation
import ZeehoSystemShared

/// 电池采样台账单条记录（兼容旧版 zeehocoui.ios.ledger.v2.* JSON 字段格式）
struct NativeBatteryRecord: Codable, Equatable, Identifiable {
    var t: Int64       // Unix 毫秒
    var v: Double?     // 电压 V
    var a: Double?     // 电流 A
    var w: Double?     // 功率 W
    var soc: Double    // 电量百分比（支持 BMS 实数或车机整数）
    var temp: Double?  // 温度 °C
    var chg: Int       // 1=充电中, 0=未充电, 2=充满
    var odo: Double    // 总里程（米或公里，由 normalizeOdoKm 自动归一化）

    var id: Int64 { t }
}

/// 电池铭牌与续航来源配置（连接蓝牙 BMS 后自动按真实总串数/总容量覆盖并持久化）
enum RangeDisplayMode: String, Codable, CaseIterable, Identifiable {
    case vehicle = "vehicle"
    case estimated = "estimated"
    case custom = "custom"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .vehicle: return "车机原厂续航"
        case .estimated: return "软件估算续航"
        case .custom: return "自定义满电续航"
        }
    }
}

struct VehicleBatteryPreferences: Codable, Equatable {
    var rangeMode: RangeDisplayMode = .estimated
    var customFullRangeKm: Double = 120.0
    var nominalVoltageV: Double = 72.0
    var capacityAh: Double = 70.0
    var seriesCells: Int? = 20
    var chemistry: String = "三元锂"
    var dualBatteryDisplay: Bool = false
    var autoSyncedFromBms: Bool = false
    var userLockedNominalVoltage: Bool = false
    var bmsSyncedSignature: String = ""
    var chargeCorrectionEnabled: Bool = true
    var chargeTimeScale: Double = 1.00

    init() {}

    private enum CodingKeys: String, CodingKey {
        case rangeMode, customFullRangeKm, nominalVoltageV, capacityAh, seriesCells, chemistry
        case dualBatteryDisplay, autoSyncedFromBms, userLockedNominalVoltage, bmsSyncedSignature
        case chargeCorrectionEnabled, chargeTimeScale
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rangeMode = (try? c.decode(RangeDisplayMode.self, forKey: .rangeMode)) ?? .estimated
        customFullRangeKm = (try? c.decode(Double.self, forKey: .customFullRangeKm)) ?? 120.0
        nominalVoltageV = (try? c.decode(Double.self, forKey: .nominalVoltageV)) ?? 72.0
        capacityAh = (try? c.decode(Double.self, forKey: .capacityAh)) ?? 70.0
        seriesCells = try? c.decodeIfPresent(Int.self, forKey: .seriesCells)
        chemistry = (try? c.decode(String.self, forKey: .chemistry)) ?? "三元锂"
        dualBatteryDisplay = (try? c.decode(Bool.self, forKey: .dualBatteryDisplay)) ?? false
        autoSyncedFromBms = (try? c.decode(Bool.self, forKey: .autoSyncedFromBms)) ?? false
        userLockedNominalVoltage = (try? c.decode(Bool.self, forKey: .userLockedNominalVoltage)) ?? false
        bmsSyncedSignature = (try? c.decode(String.self, forKey: .bmsSyncedSignature)) ?? ""
        chargeCorrectionEnabled = (try? c.decode(Bool.self, forKey: .chargeCorrectionEnabled)) ?? true
        chargeTimeScale = (try? c.decode(Double.self, forKey: .chargeTimeScale)) ?? 1.00
    }

    var ratedWh: Double {
        let base = nominalVoltageV * capacityAh * (dualBatteryDisplay ? 2.0 : 1.0)
        return (base.isFinite && base >= 200) ? base : 5040.0
    }

    var ratedKwh: Double {
        (ratedWh / 10.0).rounded() / 100.0
    }
}

/// Z-Link 软件估算续航结果（含自学习进度百分比、学习段数与能耗指标）
struct ZLinkRangeEstimateResult: Equatable {
    var fullKm: Double?
    var remainingKm: Double?
    var learningProgressPct: Int // 0..100（累计学满 60% 真实放电后达 100%）
    var segmentCount: Int
    var totalLearnedSocDrop: Double
    var standbyRatePctPerDay: Double
    var whPerKm: Double?
    var kmPerTenPercent: Double?
    var drivenKmSinceCharge: Double?
    var usedSocSinceCharge: Double?
    var lowReserve: Bool
    var isColdStartBlended: Bool
}

/// Z-Link 充电时间自学习校准与实时充满预计结果
struct ZLinkChargeCalibrationResult: Equatable {
    var calibratedSpanPct: Int = 0
    var efficiencyPct: Int? = nil
    var hasCvCurve: Bool = false
    var cvSlowdownFactor: Double = 1.65
    var sampleMinutes: Double = 0.0
}

struct ZLinkChargeEtaResult: Equatable {
    var remainingMinutes: Double
    var finishDate: Date
    var ratePctPerHour: Double
    var usedCorrection: Bool

    var formattedRemaining: String {
        let mins = Int(remainingMinutes.rounded())
        if mins <= 0 { return "即将充满" }
        if mins < 60 { return "\(mins) 分钟" }
        let h = mins / 60
        let m = mins % 60
        return m > 0 ? "\(h) 小时 \(m) 分钟" : "\(h) 小时"
    }

    var formattedFinishClock: String {
        ZeehoCloudClient.formatDate(finishDate, "HH:mm")
    }
}

/// 1:1 移植 Z-Link 软件估算续航引擎（RangeLearner）与充电时间修正引擎（ChargeTimeLearner），并针对 70Ah 大电池优化自学习灵敏度
enum ZLinkRangeAndChargeAlgorithms {
    static let reserveSoc = 5.0
    private static let minSegmentKm = 1.2
    private static let minSegmentDSoc = 1.5
    private static let maxSegmentGapMs: Int64 = 72 * 3_600_000
    private static let maxRealisticSpeedKph = 135.0
    private static let minFullRangeKm = 20.0
    private static let maxFullRangeKm = 360.0
    private static let halfLifeDays = 14.0
    static let coldStartFullWeightDSoc = 40.0
    private static let defaultWhPerKm = 42.0
    private static let minStandbyHours = 4.0
    private static let maxStandbyPctPerDay = 5.0
    private static let cvThresholdSoc = 85.0

    static func usableSoc(_ soc: Double) -> Double {
        max(0.0, soc - reserveSoc)
    }

    private struct Sample {
        let timeMs: Int64
        let odoKm: Double
        let soc: Double
        let charging: Bool
    }

    private struct Segment {
        let startMs: Int64
        let endMs: Int64
        let dKm: Double
        let rawDSoc: Double
        let parkedHours: Double
    }

    private struct StandbySample {
        let endMs: Int64
        let hours: Double
        let dSoc: Double
    }

    static func estimateRange(
        records: [NativeBatteryRecord],
        cloudTracks: [RideTrack] = [],
        currentSoc: Double?,
        currentOdometerKm: Double?,
        isCharging: Bool,
        apiReportedRangeKm: Double?,
        batteryTotalWh: Double?,
        tireFactor: Double = 1.0,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> ZLinkRangeEstimateResult {
        guard let soc = currentSoc, soc.isFinite, (0.0...100.0).contains(soc) else {
            return ZLinkRangeEstimateResult(
                fullKm: nil, remainingKm: nil, learningProgressPct: 0, segmentCount: 0,
                totalLearnedSocDrop: 0, standbyRatePctPerDay: 0, whPerKm: nil, kmPerTenPercent: nil,
                drivenKmSinceCharge: nil, usedSocSinceCharge: nil, lowReserve: false, isColdStartBlended: true
            )
        }
        let factor = (tireFactor.isFinite && (0.8...1.3).contains(tireFactor)) ? tireFactor : 1.0
        let lowReserve = soc > 0 && soc <= reserveSoc

        var samples: [Sample] = []
        for r in records {
            if r.t <= 0 || r.t > nowMs + 60_000 { continue }
            if !(0.0...100.0).contains(r.soc) || r.odo < 0 { continue }
            let odoKm = normalizeOdoKm(r.odo, currentOdoKm: currentOdometerKm) * factor
            samples.append(Sample(timeMs: r.t, odoKm: odoKm, soc: r.soc, charging: r.chg == 1))
        }
        if let curOdo = currentOdometerKm, curOdo.isFinite, curOdo >= 0 {
            let scaled = curOdo * factor
            if let lastSample = samples.last {
                if nowMs > lastSample.timeMs {
                    samples.append(Sample(timeMs: nowMs, odoKm: scaled, soc: soc, charging: isCharging))
                }
            } else {
                samples.append(Sample(timeMs: nowMs, odoKm: scaled, soc: soc, charging: isCharging))
            }
        }
        samples.sort { $0.timeMs < $1.timeMs }

        var segments: [Segment] = []
        var standbySamples: [StandbySample] = []
        var segStart: Sample?
        var segLast: Sample?
        var segParkedHours = 0.0
        var lastChargeEnd: Sample?

        func flushSegment() {
            let s0 = segStart
            let s1 = segLast
            let parked = segParkedHours
            segStart = nil
            segLast = nil
            segParkedHours = 0.0
            guard let a = s0, let b = s1, b.timeMs > a.timeMs else { return }
            let dKm = b.odoKm - a.odoKm
            let dSoc = a.soc - b.soc
            if dKm >= minSegmentKm && dSoc >= minSegmentDSoc {
                let hours = Double(b.timeMs - a.timeMs) / 3_600_000.0
                if hours > 0 && (dKm / hours) <= maxRealisticSpeedKph {
                    segments.append(Segment(startMs: a.timeMs, endMs: b.timeMs, dKm: dKm, rawDSoc: dSoc, parkedHours: parked))
                }
            }
        }

        for s in samples {
            if s.charging {
                flushSegment()
                lastChargeEnd = s
                continue
            }
            guard let prev = segLast else {
                segStart = s
                segLast = s
                segParkedHours = 0.0
                continue
            }
            let dtMs = s.timeMs - prev.timeMs
            if dtMs <= 0 { continue }
            let dKmStep = s.odoKm - prev.odoKm
            let dSocStep = prev.soc - s.soc

            if dSocStep <= -2.0 || dKmStep < -0.5 {
                flushSegment()
                if dSocStep <= -2.0 { lastChargeEnd = s }
                segStart = s
                segLast = s
                segParkedHours = 0.0
                continue
            }

            let stepHours = Double(dtMs) / 3_600_000.0
            if dKmStep <= 0.05 && stepHours >= minStandbyHours {
                segParkedHours += stepHours
                if (0.5...15.0).contains(dSocStep) {
                    let pctPerDay = dSocStep / (stepHours / 24.0)
                    if (0.0...maxStandbyPctPerDay).contains(pctPerDay) {
                        standbySamples.append(StandbySample(endMs: s.timeMs, hours: stepHours, dSoc: dSocStep))
                    }
                }
            }

            if dtMs > maxSegmentGapMs || (dKmStep > 0.5 && stepHours > 0 && (dKmStep / stepHours) > maxRealisticSpeedKph) {
                flushSegment()
                segStart = s
                segLast = s
                segParkedHours = 0.0
                continue
            }

            segLast = s
            let accKm = s.odoKm - (segStart?.odoKm ?? s.odoKm)
            let accSoc = (segStart?.soc ?? s.soc) - s.soc
            if accSoc >= 10.0 && accKm >= 4.0 {
                flushSegment()
                segStart = s
                segLast = s
                segParkedHours = 0.0
            }
        }
        flushSegment()

        let standbyRate = computeStandbyRate(standbySamples, nowMs: nowMs)
        var totalLearnedDSoc = 0.0
        var weightedFullRanges: [(Double, Double)] = []
        var learnedSegments = 0

        for seg in segments {
            let standbyDrop = standbyRate * (seg.parkedHours / 24.0)
            let netDSoc = max(seg.rawDSoc * 0.55, seg.rawDSoc - standbyDrop)
            if netDSoc < minSegmentDSoc { continue }
            let fullKm = (seg.dKm / netDSoc) * 100.0
            if !(minFullRangeKm...maxFullRangeKm).contains(fullKm) { continue }

            let ageDays = max(0.0, Double(nowMs - seg.endMs) / 86_400_000.0)
            let timeWeight = exp(-log(2.0) * ageDays / halfLifeDays)
            let depthWeight = max(0.22, min(1.0, netDSoc / 12.0))
            weightedFullRanges.append((fullKm, timeWeight * depthWeight))
            totalLearnedDSoc += netDSoc
            learnedSegments += 1
        }

        // 若本机台账学习样本尚少，自动吸收云端行程轨迹中带实测掉电量 (socUsed) 的有效路段，避免新装 App 长期卡 0%！
        if totalLearnedDSoc < coldStartFullWeightDSoc && !cloudTracks.isEmpty {
            for t in cloudTracks {
                let dKm = t.mileageKm * factor
                guard dKm >= minSegmentKm, let used = t.socUsed, used >= minSegmentDSoc, used <= 95.0 else { continue }
                let fullKm = (dKm / used) * 100.0
                guard (minFullRangeKm...maxFullRangeKm).contains(fullKm) else { continue }
                let endMs = t.endEpochMs ?? t.startEpochMs ?? nowMs
                let ageDays = max(0.0, Double(nowMs - endMs) / 86_400_000.0)
                let timeWeight = exp(-log(2.0) * ageDays / halfLifeDays) * 0.75
                let depthWeight = max(0.20, min(0.85, used / 12.0))
                weightedFullRanges.append((fullKm, timeWeight * depthWeight))
                totalLearnedDSoc += used
                learnedSegments += 1
            }
        }

        let learnedFullKm: Double? = {
            guard !weightedFullRanges.isEmpty else { return nil }
            let center = weightedMedian(weightedFullRanges)
            let lo = center * 0.65
            let hi = center * 1.35
            var wSum = 0.0
            var vSum = 0.0
            for (v, w) in weightedFullRanges {
                wSum += w
                vSum += min(hi, max(lo, v)) * w
            }
            guard wSum > 0 else { return nil }
            let val = vSum / wSum
            return (val.isFinite && (minFullRangeKm...maxFullRangeKm).contains(val)) ? val : nil
        }()

        let usable = usableSoc(soc)
        let simpleAnchorKm: Double? = {
            if let wh = batteryTotalWh, wh.isFinite, (300.0...20_000.0).contains(wh) {
                return min(maxFullRangeKm, max(minFullRangeKm, wh / defaultWhPerKm))
            }
            if let api = apiReportedRangeKm, api.isFinite, api > 0, usable >= 10.0 {
                return min(maxFullRangeKm, max(minFullRangeKm, api / (usable / 100.0)))
            }
            return nil
        }()

        // 实时自学习融合：一旦学到真实骑行掉电段，立刻以平滑权重动态修正满电续航（不再死锁冷启动基准）
        let finalFullKm: Double?
        let isBlended: Bool
        if let learned = learnedFullKm, let anchor = simpleAnchorKm, totalLearnedDSoc < coldStartFullWeightDSoc {
            let alpha = min(1.0, max(0.22, totalLearnedDSoc / coldStartFullWeightDSoc))
            finalFullKm = learned * alpha + anchor * (1.0 - alpha)
            isBlended = true
        } else if let learned = learnedFullKm {
            finalFullKm = learned
            isBlended = false
        } else if let anchor = simpleAnchorKm {
            // 纯冷启动但已有车机上报剩余续航时，做轻度实车校准（避免 70Ah 大电池永远只显示固定 120.0）
            if let api = apiReportedRangeKm, api.isFinite, api > 5.0, usable >= 15.0 {
                let apiFull = min(maxFullRangeKm, max(minFullRangeKm, api / (usable / 100.0)))
                // 仅当车机推算在合理物理区间内（铭牌基准的 0.65~1.35 倍）才温和融合 25%
                if apiFull >= anchor * 0.65 && apiFull <= anchor * 1.35 {
                    finalFullKm = anchor * 0.75 + apiFull * 0.25
                } else {
                    finalFullKm = anchor
                }
            } else {
                finalFullKm = anchor
            }
            isBlended = true
        } else {
            finalFullKm = nil
            isBlended = true
        }

        let progressPct = min(100, max(0, Int(((totalLearnedDSoc / coldStartFullWeightDSoc) * 100.0).rounded())))
        let whPerKm: Double? = {
            guard let full = finalFullKm, full > 0, let wh = batteryTotalWh, wh > 0 else { return nil }
            return round1(wh / full)
        }()
        let curScaled = currentOdometerKm.map { $0 * factor }
        let drivenSince: Double? = {
            guard let anchor = lastChargeEnd, let cur = curScaled, cur >= anchor.odoKm else { return nil }
            return round1(cur - anchor.odoKm)
        }()
        let usedSince: Double? = {
            guard let anchor = lastChargeEnd, !isCharging, anchor.soc >= soc else { return nil }
            return round1(anchor.soc - soc)
        }()

        guard let full = finalFullKm else {
            return ZLinkRangeEstimateResult(
                fullKm: nil,
                remainingKm: apiReportedRangeKm.map(round1),
                learningProgressPct: progressPct,
                segmentCount: learnedSegments,
                totalLearnedSocDrop: round1(totalLearnedDSoc),
                standbyRatePctPerDay: round1(standbyRate),
                whPerKm: nil,
                kmPerTenPercent: nil,
                drivenKmSinceCharge: drivenSince,
                usedSocSinceCharge: usedSince,
                lowReserve: lowReserve,
                isColdStartBlended: true
            )
        }

        return ZLinkRangeEstimateResult(
            fullKm: round1(full),
            remainingKm: round1(full * usable / 100.0),
            learningProgressPct: progressPct,
            segmentCount: learnedSegments,
            totalLearnedSocDrop: round1(totalLearnedDSoc),
            standbyRatePctPerDay: round1(standbyRate),
            whPerKm: whPerKm,
            kmPerTenPercent: round1(full / 10.0),
            drivenKmSinceCharge: drivenSince,
            usedSocSinceCharge: usedSince,
            lowReserve: lowReserve,
            isColdStartBlended: isBlended
        )
    }

    static func calibrateChargeTime(
        records: [NativeBatteryRecord],
        batteryTotalWh: Double?,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> ZLinkChargeCalibrationResult {
        let charging = records
            .filter { $0.chg == 1 && (0.0...100.0).contains($0.soc) && $0.t > 0 && $0.t <= nowMs }
            .sorted { $0.t < $1.t }
        guard charging.count >= 2 else { return ZLinkChargeCalibrationResult() }

        var covered = [Bool](repeating: false, count: 100)
        var totalMinutes = 0.0
        var ccWh = 0.0
        var ccSoc = 0.0
        var ccHours = 0.0
        var cvSoc = 0.0
        var cvHours = 0.0

        for i in 1..<charging.count {
            let prev = charging[i - 1]
            let cur = charging[i]
            let dtMs = cur.t - prev.t
            guard dtMs >= 1_000, dtMs <= 15 * 60_000 else { continue }
            let dSoc = cur.soc - prev.soc
            guard dSoc >= 0 else { continue }

            let dtHours = Double(dtMs) / 3_600_000.0
            totalMinutes += Double(dtMs) / 60_000.0
            let lo = min(99, max(0, Int(prev.soc.rounded())))
            let hi = min(99, max(0, Int(cur.soc.rounded())))
            if lo <= hi {
                for b in lo...hi { covered[b] = true }
            }

            let avgW = averagePowerW(prev, cur)
            if dSoc > 0 {
                let midSoc = (prev.soc + cur.soc) * 0.5
                if midSoc < cvThresholdSoc {
                    ccSoc += dSoc
                    ccHours += dtHours
                    if let w = avgW { ccWh += w * dtHours }
                } else {
                    cvSoc += dSoc
                    cvHours += dtHours
                }
            }
        }

        let spanPct = covered.filter { $0 }.count
        let effPct: Int? = {
            guard let wh = batteryTotalWh, (300.0...20_000.0).contains(wh), ccSoc >= 5.0, ccWh > 5.0 else { return nil }
            let theoretical = wh * (ccSoc / 100.0)
            guard theoretical > 1.0 else { return nil }
            return min(135, max(70, Int(((ccWh / theoretical) * 100.0).rounded())))
        }()
        let hasCv = cvSoc >= 4.0 && cvHours > 0.05
        let cvFactor: Double = {
            guard hasCv, ccSoc >= 8.0, ccHours > 0.05 else { return 1.65 }
            let ccRate = ccSoc / ccHours
            let cvRate = cvSoc / cvHours
            guard cvRate > 0.1, ccRate > 0.1 else { return 1.65 }
            return min(3.20, max(1.10, ccRate / cvRate))
        }()

        return ZLinkChargeCalibrationResult(
            calibratedSpanPct: spanPct,
            efficiencyPct: effPct,
            hasCvCurve: hasCv,
            cvSlowdownFactor: cvFactor,
            sampleMinutes: totalMinutes
        )
    }

    static func estimateChargeEta(
        currentSoc: Double?,
        currentPowerW: Double?,
        batteryTotalWh: Double?,
        calibration: ZLinkChargeCalibrationResult,
        correctionEnabled: Bool,
        scale: Double,
        fallbackMinutes: Int?,
        now: Date = Date()
    ) -> ZLinkChargeEtaResult? {
        let safeScale = (scale.isFinite && (0.5...2.0).contains(scale)) ? scale : 1.0
        if let soc = currentSoc, soc >= 99.5 {
            return ZLinkChargeEtaResult(remainingMinutes: 0, finishDate: now, ratePctPerHour: 0, usedCorrection: correctionEnabled)
        }
        let absPower: Double? = {
            guard let p = currentPowerW, p.isFinite else { return nil }
            let v = abs(p)
            return (20.0...25_000.0).contains(v) ? v : nil
        }()

        let rawMinutes: Double?
        if correctionEnabled,
           let soc = currentSoc, (0.0...100.0).contains(soc),
           let power = absPower,
           let totalWh = batteryTotalWh, (300.0...20_000.0).contains(totalWh) {
            let effRatio = min(1.35, max(0.70, Double(calibration.efficiencyPct ?? 105) / 100.0))
            let ccRemain = max(0.0, min(cvThresholdSoc, 100.0) - soc)
            let cvRemain = max(0.0, 100.0 - max(soc, cvThresholdSoc))
            let ccHours = ccRemain > 0 ? (totalWh * (ccRemain / 100.0) * effRatio) / power : 0
            let factor = soc >= cvThresholdSoc ? (1.0 + (calibration.cvSlowdownFactor - 1.0) * 0.45) : calibration.cvSlowdownFactor
            let cvHours = cvRemain > 0 ? (totalWh * (cvRemain / 100.0) * effRatio * factor) / power : 0
            let mins = (ccHours + cvHours) * 60.0
            rawMinutes = (mins.isFinite && (1.0...1440.0).contains(mins)) ? mins : fallbackMinutes.map(Double.init)
        } else {
            rawMinutes = fallbackMinutes.flatMap { $0 > 0 ? Double($0) : nil }
        }

        guard let baseMins = rawMinutes else { return nil }
        let adjusted = min(1440.0, max(1.0, baseMins * safeScale))
        let remainSoc = currentSoc.map { max(0.0, 100.0 - $0) } ?? 0.0
        let rate = (adjusted > 0 && remainSoc > 0) ? min(200.0, max(0.1, remainSoc / (adjusted / 60.0))) : 0.0
        return ZLinkChargeEtaResult(
            remainingMinutes: adjusted,
            finishDate: now.addingTimeInterval(adjusted * 60.0),
            ratePctPerHour: rate,
            usedCorrection: correctionEnabled
        )
    }

    private static func averagePowerW(_ a: NativeBatteryRecord, _ b: NativeBatteryRecord) -> Double? {
        func single(_ r: NativeBatteryRecord) -> Double? {
            if let w = r.w, w.isFinite, (20.0...25_000.0).contains(abs(w)) { return abs(w) }
            if let v = r.v, let cur = r.a, v.isFinite, cur.isFinite, (10.0...200.0).contains(v) {
                let p = abs(v * cur)
                if (20.0...25_000.0).contains(p) { return p }
            }
            return nil
        }
        let items = [single(a), single(b)].compactMap { $0 }
        guard !items.isEmpty else { return nil }
        return items.reduce(0, +) / Double(items.count)
    }

    private static func normalizeOdoKm(_ rawOdo: Double, currentOdoKm: Double?) -> Double {
        guard rawOdo > 0 else { return 0 }
        if let cur = currentOdoKm, cur > 10.0 {
            let asMeters = rawOdo / 1000.0
            return abs(asMeters - cur) <= abs(rawOdo - cur) ? asMeters : rawOdo
        }
        return rawOdo > 50_000.0 ? (rawOdo / 1000.0) : rawOdo
    }

    private static func computeStandbyRate(_ samples: [StandbySample], nowMs: Int64) -> Double {
        guard !samples.isEmpty else { return 0 }
        let pairs: [(Double, Double)] = samples.map { s in
            let pct = min(maxStandbyPctPerDay, max(0.0, s.dSoc / (s.hours / 24.0)))
            let ageDays = max(0.0, Double(nowMs - s.endMs) / 86_400_000.0)
            let w = exp(-log(2.0) * ageDays / halfLifeDays) * min(1.0, s.hours / 24.0)
            return (pct, w)
        }
        return min(maxStandbyPctPerDay, max(0.0, weightedMedian(pairs)))
    }

    private static func weightedMedian(_ values: [(Double, Double)]) -> Double {
        let sorted = values.sorted { $0.0 < $1.0 }
        let total = sorted.reduce(0.0) { $0 + $1.1 }
        guard total > 0 else { return sorted[sorted.count / 2].0 }
        var acc = 0.0
        for (v, w) in sorted {
            acc += w
            if acc >= total * 0.5 { return v }
        }
        return sorted.last?.0 ?? 0
    }

    static func round1(_ value: Double) -> Double {
        floor(value * 10.0 + 0.5) / 10.0
    }
}

// MARK: - Z-Link 充放电台账会话切分与去噪引擎（单源驱动电池详情汇总 + 充放电台账明细页）

enum BatteryLedgerSessionKind: String, Codable, CaseIterable, Identifiable {
    case charge = "charge"
    case discharge = "discharge"

    var id: String { rawValue }
    var title: String { self == .charge ? "充电" : "放电" }
}

struct BatteryLedgerSession: Identifiable, Equatable {
    let id: String
    let kind: BatteryLedgerSessionKind
    let startMs: Int64
    let endMs: Int64
    let startSoc: Double
    let endSoc: Double
    let energyKwh: Double
    let distanceKm: Double
    let avgPowerW: Double?
    let peakPowerW: Double?
    let startVoltageV: Double?
    let endVoltageV: Double?
    let maxTempC: Double?
    let sampleCount: Int
    let isOngoing: Bool

    var durationMinutes: Int {
        max(1, Int((endMs - startMs) / 60_000))
    }

    var deltaSoc: Double {
        kind == .charge ? max(0, endSoc - startSoc) : max(0, startSoc - endSoc)
    }

    var whPerKm: Double? {
        guard kind == .discharge, distanceKm >= 0.3, energyKwh > 0 else { return nil }
        let val = (energyKwh * 1000.0) / distanceKm
        return (10.0...250.0).contains(val) ? val : nil
    }

    var formattedDuration: String {
        let mins = durationMinutes
        if mins < 60 { return "\(mins) 分钟" }
        let h = mins / 60
        let m = mins % 60
        return m > 0 ? "\(h) 小时 \(m) 分" : "\(h) 小时"
    }
}

struct BatteryLedgerSummary: Equatable {
    var chargeSessions: Int = 0
    var dischargeTrips: Int = 0
    var chargedKwh: Double = 0
    var dischargedKwh: Double = 0
    var totalDischargeKm: Double = 0
    var sessions: [BatteryLedgerSession] = []
    var cleanedRecords: [NativeBatteryRecord] = []
}

/// 1:1 对齐 Z-Link 的本地充放电台账切分引擎：
/// 1) 严格以 `chg == 1` 识别充电（杜绝云端负功率放电被误判为充电导致 400+ 假分段）；
/// 2) 3 点抗抖动滤波消除 ANT BMS（实数 SOC）与云端（整数 SOC）交替上报产生的 ±2~3% 锯齿假放电；
/// 3) 充电短暂停顿（≤25 分钟且未移动）自动合并为同一次充电；放电按真实位移（≥0.3 km）或持续无反弹掉电归并（短停 ≤15 分钟视为同一趟）；
/// 4) 电池详情页摘要与「充放电台账」明细页严格共享同一结果，绝不拿云端整月微段轨迹数硬盖本地台账。
enum ZLinkBatteryLedgerEngine {
    private static let chargeMergeGapMs: Int64 = 25 * 60_000
    private static let dischargeIdleSplitMs: Int64 = 15 * 60_000
    private static let maxPowerIntegrateGapMs: Int64 = 10 * 60_000
    private static let ongoingChargeFreshMs: Int64 = 15 * 60_000
    private static let minDischargeDistanceKm: Double = 0.3
    private static let maxRealisticSpeedKph: Double = 160.0

    private struct CleanPoint {
        let t: Int64
        let soc: Double
        let v: Double?
        let a: Double?
        let w: Double?
        let temp: Double?
        let chg: Int
        let odoKm: Double
    }

    static func analyzeCurrentMonth(
        records: [NativeBatteryRecord],
        ratedKwh: Double,
        currentOdometerKm: Double? = nil,
        learnedWhPerKm: Double? = nil,
        now: Date = Date()
    ) -> BatteryLedgerSummary {
        let cal = Calendar.current
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now
        let cutoffMs = Int64(monthStart.timeIntervalSince1970 * 1000)
        return analyze(
            records: records,
            sinceMs: cutoffMs,
            ratedKwh: ratedKwh,
            currentOdometerKm: currentOdometerKm,
            learnedWhPerKm: learnedWhPerKm,
            nowMs: Int64(now.timeIntervalSince1970 * 1000)
        )
    }

    static func analyze(
        records: [NativeBatteryRecord],
        sinceMs: Int64,
        ratedKwh: Double,
        currentOdometerKm: Double? = nil,
        learnedWhPerKm: Double? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> BatteryLedgerSummary {
        let safeRatedKwh = (ratedKwh.isFinite && (0.2...30.0).contains(ratedKwh)) ? ratedKwh : 5.04
        let safeWhPerKm = learnedWhPerKm.flatMap { ($0.isFinite && (15.0...150.0).contains($0)) ? $0 : nil } ?? 42.0

        // 1. 过滤有效窗口采样、按时间戳升序去重并归一化里程（米/公里）
        let rawFiltered = records
            .filter { $0.t >= sinceMs && $0.t <= nowMs + 60_000 && (0.0...100.0).contains($0.soc) }
            .sorted { $0.t < $1.t }
        guard !rawFiltered.isEmpty else { return BatteryLedgerSummary() }

        var deduped: [NativeBatteryRecord] = []
        deduped.reserveCapacity(rawFiltered.count)
        for rec in rawFiltered {
            if let last = deduped.last, last.t == rec.t {
                deduped[deduped.count - 1] = rec
            } else {
                deduped.append(rec)
            }
        }

        let normalized: [CleanPoint] = deduped.map { r in
            CleanPoint(
                t: r.t,
                soc: r.soc,
                v: r.v.flatMap { ($0.isFinite && (10.0...220.0).contains($0)) ? $0 : nil },
                a: r.a.flatMap { ($0.isFinite && abs($0) <= 500.0) ? $0 : nil },
                w: r.w.flatMap { ($0.isFinite && abs($0) <= 30_000.0) ? $0 : nil },
                temp: r.temp.flatMap { ($0.isFinite && $0 != 0 && (-40.0...120.0).contains($0)) ? $0 : nil },
                chg: r.chg,
                odoKm: normalizeOdo(r.odo, currentOdoKm: currentOdometerKm)
            )
        }

        // 2. 两轮 3 点抗抖动滤波：清除 BMS 与云端交替上报导致的瞬时 SOC/chg 尖峰噪声
        let pts = despike(despike(normalized))
        let cleanedRaw: [NativeBatteryRecord] = pts.map { p in
            NativeBatteryRecord(t: p.t, v: p.v, a: p.a, w: p.w, soc: p.soc, temp: p.temp, chg: p.chg, odo: p.odoKm)
        }
        guard !pts.isEmpty else { return BatteryLedgerSummary() }

        // 3. 切分充电会话（允许充电过程中 ≤25min 且无位移的短暂断连/单帧抖动无缝合并）
        var chargeBuckets: [[CleanPoint]] = []
        var activeCharge: [CleanPoint] = []

        for p in pts {
            if p.chg == 1 {
                if let last = activeCharge.last {
                    let gap = p.t - last.t
                    let moved = (last.odoKm > 1.0 && p.odoKm > 1.0) ? max(0, p.odoKm - last.odoKm) : 0
                    let bigDrop = (last.soc - p.soc) >= 3.0
                    if gap > chargeMergeGapMs || moved >= 0.2 || bigDrop {
                        chargeBuckets.append(activeCharge)
                        activeCharge = [p]
                    } else {
                        activeCharge.append(p)
                    }
                } else {
                    activeCharge = [p]
                }
            } else if !activeCharge.isEmpty, let last = activeCharge.last {
                let gap = p.t - last.t
                let moved = (last.odoKm > 1.0 && p.odoKm > 1.0) ? max(0, p.odoKm - last.odoKm) : 0
                let bigDrop = (last.soc - p.soc) >= 3.0
                if gap > chargeMergeGapMs || moved >= 0.2 || bigDrop || p.chg == 2 {
                    chargeBuckets.append(activeCharge)
                    activeCharge = []
                }
            }
        }
        if !activeCharge.isEmpty {
            chargeBuckets.append(activeCharge)
        }

        // 记录归属于有效充电会话的时间区间，避免放电扫描误把充电中途的 1 帧抖动当放电
        var sessions: [BatteryLedgerSession] = []
        var chargeIntervals: [(Int64, Int64)] = []
        let lastGlobalTime = pts.last?.t ?? 0

        for bucket in chargeBuckets {
            guard let first = bucket.first, let last = bucket.last else { continue }
            let startSoc = first.soc
            let endSoc = max(last.soc, bucket.map(\.soc).max() ?? last.soc)
            let deltaSoc = max(0, endSoc - startSoc)
            let durMs = max(0, last.t - first.t)
            let isOngoing = (last.t == lastGlobalTime) && (nowMs - last.t <= ongoingChargeFreshMs)

            let powerStats = integratePower(bucket)
            let socKwh = safeRatedKwh * (deltaSoc / 100.0)
            let coverage = durMs > 0 ? (Double(powerStats.coveredMs) / Double(durMs)) : 0
            let energyKwh: Double = {
                if coverage >= 0.55 && powerStats.kwh > 0 {
                    if deltaSoc >= 2.0 {
                        let lo = socKwh * 0.70
                        let hi = max(socKwh * 1.45, 0.05)
                        return min(hi, max(lo, powerStats.kwh))
                    }
                    return powerStats.kwh
                }
                if socKwh > 0 { return socKwh }
                return powerStats.kwh
            }()

            let validCompleted = deltaSoc >= 1.0 || (durMs >= 5 * 60_000 && energyKwh >= 0.03)
            let validOngoing = isOngoing && (deltaSoc >= 0.3 || durMs >= 2 * 60_000 || (powerStats.peakW ?? 0) >= 30)
            guard validCompleted || validOngoing else { continue }

            chargeIntervals.append((first.t, last.t))
            sessions.append(BatteryLedgerSession(
                id: "charge-\(first.t)",
                kind: .charge,
                startMs: first.t,
                endMs: last.t,
                startSoc: round1(startSoc),
                endSoc: round1(endSoc),
                energyKwh: round2(energyKwh),
                distanceKm: 0,
                avgPowerW: powerStats.avgW.map { $0.rounded() },
                peakPowerW: powerStats.peakW.map { $0.rounded() },
                startVoltageV: first.v,
                endVoltageV: last.v,
                maxTempC: bucket.compactMap(\.temp).max(),
                sampleCount: bucket.count,
                isOngoing: isOngoing
            ))
        }
        // 4. 切分放电趟次（保留非主动充电点含充满锚点，按真实骑行里程或持续无反弹掉电分段）
        func isInsideCharge(_ t: Int64) -> Bool {
            for iv in chargeIntervals where t >= iv.0 && t <= iv.1 {
                return true
            }
            return false
        }

        let nonChargePts = pts.filter { $0.chg != 1 && !isInsideCharge($0.t) }
        var dischargeSessions = extractDischargeTrips(
            points: nonChargePts,
            chargeIntervals: chargeIntervals,
            ratedKwh: safeRatedKwh,
            defaultWhPerKm: safeWhPerKm
        )

        // 合并相邻 ≤10 分钟且中间无充电的碎片放电段
        dischargeSessions = coalesceDischargeTrips(dischargeSessions, chargeIntervals: chargeIntervals, ratedKwh: safeRatedKwh)

        sessions.append(contentsOf: dischargeSessions)
        sessions.sort { $0.startMs > $1.startMs }

        let charges = sessions.filter { $0.kind == .charge }
        let discharges = sessions.filter { $0.kind == .discharge }
        let chargedKwh = charges.reduce(0.0) { $0 + $1.energyKwh }
        let dischargedKwh = discharges.reduce(0.0) { $0 + $1.energyKwh }
        let totalKm = discharges.reduce(0.0) { $0 + $1.distanceKm }

        return BatteryLedgerSummary(
            chargeSessions: charges.count,
            dischargeTrips: discharges.count,
            chargedKwh: round2(chargedKwh),
            dischargedKwh: round2(dischargedKwh),
            totalDischargeKm: round1(totalKm),
            sessions: sessions,
            cleanedRecords: cleanedRaw
        )
    }

    private static func extractDischargeTrips(
        points: [CleanPoint],
        chargeIntervals: [(Int64, Int64)],
        ratedKwh: Double,
        defaultWhPerKm: Double
    ) -> [BatteryLedgerSession] {
        guard points.count >= 2 else { return [] }

        func hasChargeBetween(_ t0: Int64, _ t1: Int64) -> Bool {
            for iv in chargeIntervals where iv.1 >= t0 && iv.0 <= t1 {
                return true
            }
            return false
        }

        var result: [BatteryLedgerSession] = []
        var tripPoints: [CleanPoint] = []
        var lastMoveIdx = -1

        func flushTrip(nextPoint: CleanPoint?) {
            defer {
                tripPoints.removeAll(keepingCapacity: true)
                lastMoveIdx = -1
            }
            guard tripPoints.count >= 2 else { return }
            let endIdx: Int = {
                if lastMoveIdx >= 0 && lastMoveIdx < tripPoints.count {
                    // 停车后 5 分钟内如果 SOC 刚稳定回落，纳入终点；否则裁掉长时静置尾巴
                    var best = lastMoveIdx
                    let moveT = tripPoints[lastMoveIdx].t
                    var k = lastMoveIdx + 1
                    while k < tripPoints.count {
                        let candidate = tripPoints[k]
                        if candidate.t - moveT <= 5 * 60_000 && candidate.soc <= tripPoints[best].soc {
                            best = k
                        } else {
                            break
                        }
                        k += 1
                    }
                    return best
                }
                return tripPoints.count - 1
            }()
            guard endIdx >= 1 else { return }
            let slice = Array(tripPoints[0...endIdx])
            guard let first = slice.first, let last = slice.last else { return }

            let durMs = max(0, last.t - first.t)
            let hasValidOdo = first.odoKm > 1.0 && last.odoKm > 1.0 && last.odoKm >= first.odoKm
            let distKm = hasValidOdo ? max(0, last.odoKm - first.odoKm) : 0
            let deltaSoc = max(0, first.soc - last.soc)

            if hasValidOdo {
                guard distKm >= minDischargeDistanceKm else { return }
                let hours = Double(durMs) / 3_600_000.0
                if hours > 0 && (distKm / hours) > maxRealisticSpeedKph { return }
                guard deltaSoc >= 0.5 || distKm >= 1.5 else { return }
            } else {
                // 旧版迁移数据（odo == 0）严格要求连续 ≥3 分钟、净掉电 ≥3.0% 且后续 30 分钟内无反弹回原电量
                guard durMs >= 3 * 60_000, deltaSoc >= 3.0 else { return }
                if let next = nextPoint,
                   next.t - last.t <= 30 * 60_000,
                   !hasChargeBetween(last.t, next.t),
                   next.soc - last.soc >= deltaSoc * 0.6 {
                    return
                }
            }

            let energyKwh: Double = {
                if deltaSoc >= 0.5 {
                    return ratedKwh * (deltaSoc / 100.0)
                }
                return (distKm * defaultWhPerKm) / 1000.0
            }()
            guard energyKwh >= 0.01 || distKm >= 0.5 else { return }

            let powerStats = integratePower(slice)
            result.append(BatteryLedgerSession(
                id: "discharge-\(first.t)",
                kind: .discharge,
                startMs: first.t,
                endMs: last.t,
                startSoc: round1(first.soc),
                endSoc: round1(last.soc),
                energyKwh: round2(energyKwh),
                distanceKm: round1(distKm),
                avgPowerW: powerStats.avgW.map { $0.rounded() },
                peakPowerW: powerStats.peakW.map { $0.rounded() },
                startVoltageV: first.v,
                endVoltageV: last.v,
                maxTempC: slice.compactMap(\.temp).max(),
                sampleCount: slice.count,
                isOngoing: false
            ))
        }

        for i in 1..<points.count {
            let prev = points[i - 1]
            let cur = points[i]
            let dtMs = cur.t - prev.t
            guard dtMs > 0 else { continue }

            // 若中间夹了充电会话，强制断开
            if hasChargeBetween(prev.t, cur.t) {
                flushTrip(nextPoint: cur)
                continue
            }

            let bothHaveOdo = prev.odoKm > 1.0 && cur.odoKm > 1.0
            let dOdo = bothHaveOdo ? (cur.odoKm - prev.odoKm) : 0
            let dSoc = prev.soc - cur.soc

            // 未记录充电但电量大幅回升（≥3%）或里程倒退，结束前一段
            if dSoc <= -3.0 || (bothHaveOdo && dOdo < -0.5) {
                flushTrip(nextPoint: cur)
                continue
            }

            let isMovingStep: Bool = {
                if bothHaveOdo {
                    return dOdo >= 0.05
                }
                // 无里程旧点：30 分钟内真实掉电 ≥0.5% 才推进放电段
                return dtMs <= 30 * 60_000 && dSoc >= 0.5
            }()

            if isMovingStep {
                if tripPoints.isEmpty {
                    tripPoints = [prev, cur]
                    lastMoveIdx = 1
                } else {
                    let lastMoveT = lastMoveIdx >= 0 ? tripPoints[lastMoveIdx].t : (tripPoints.last?.t ?? prev.t)
                    let gapHours = Double(cur.t - prev.t) / 3_600_000.0
                    let avgStepSpeed = (bothHaveOdo && gapHours > 0) ? (dOdo / gapHours) : 0
                    let parkedBetween = (prev.t - lastMoveT > dischargeIdleSplitMs)
                        || (cur.t - prev.t > 30 * 60_000 && (!bothHaveOdo || avgStepSpeed < 12.0))
                    if cur.t - lastMoveT > dischargeIdleSplitMs && parkedBetween {
                        flushTrip(nextPoint: cur)
                        tripPoints = [prev, cur]
                        lastMoveIdx = 1
                    } else {
                        tripPoints.append(cur)
                        lastMoveIdx = tripPoints.count - 1
                    }
                }
            } else if !tripPoints.isEmpty {
                let lastMoveT = lastMoveIdx >= 0 ? tripPoints[lastMoveIdx].t : (tripPoints.last?.t ?? prev.t)
                if cur.t - lastMoveT <= dischargeIdleSplitMs {
                    tripPoints.append(cur)
                } else {
                    flushTrip(nextPoint: cur)
                }
            }
        }
        flushTrip(nextPoint: nil)
        return result
    }

    private static func coalesceDischargeTrips(
        _ trips: [BatteryLedgerSession],
        chargeIntervals: [(Int64, Int64)],
        ratedKwh: Double
    ) -> [BatteryLedgerSession] {
        guard trips.count >= 2 else { return trips }
        let sorted = trips.sorted { $0.startMs < $1.startMs }
        var merged: [BatteryLedgerSession] = []
        for trip in sorted {
            guard let prev = merged.last else {
                merged.append(trip)
                continue
            }
            let gap = trip.startMs - prev.endMs
            let hasChargeInBetween = chargeIntervals.contains { $0.1 >= prev.endMs && $0.0 <= trip.startMs }
            if !hasChargeInBetween && gap >= 0 && gap <= 10 * 60_000 && trip.startSoc <= prev.endSoc + 1.5 {
                let newDelta = max(0, prev.startSoc - trip.endSoc)
                let newDist = round1(prev.distanceKm + trip.distanceKm)
                let newEnergy = newDelta >= 0.5 ? round2(ratedKwh * (newDelta / 100.0)) : round2(prev.energyKwh + trip.energyKwh)
                let peak = [prev.peakPowerW, trip.peakPowerW].compactMap { $0 }.max()
                let maxT = [prev.maxTempC, trip.maxTempC].compactMap { $0 }.max()
                merged[merged.count - 1] = BatteryLedgerSession(
                    id: prev.id,
                    kind: .discharge,
                    startMs: prev.startMs,
                    endMs: trip.endMs,
                    startSoc: prev.startSoc,
                    endSoc: trip.endSoc,
                    energyKwh: newEnergy,
                    distanceKm: newDist,
                    avgPowerW: prev.avgPowerW ?? trip.avgPowerW,
                    peakPowerW: peak,
                    startVoltageV: prev.startVoltageV,
                    endVoltageV: trip.endVoltageV,
                    maxTempC: maxT,
                    sampleCount: prev.sampleCount + trip.sampleCount,
                    isOngoing: false
                )
            } else {
                merged.append(trip)
            }
        }
        return merged
    }

    /// 3 点抗抖动滤波：清除 BMS 与云端交替上报产生的单点 SOC 尖峰（如 53 -> 50 -> 53）
    private static func despike(_ points: [CleanPoint]) -> [CleanPoint] {
        guard points.count >= 3 else { return points }
        var out: [CleanPoint] = [points[0]]
        out.reserveCapacity(points.count)
        for i in 1..<(points.count - 1) {
            let a = out.last ?? points[i - 1]
            let b = points[i]
            let c = points[i + 1]
            let spanMs = c.t - a.t
            let sameChgEnds = a.chg == c.chg
            let sameOdo: Bool = {
                let valid = [a.odoKm, b.odoKm, c.odoKm].filter { $0 > 1.0 }
                guard let lo = valid.min(), let hi = valid.max() else { return true }
                return (hi - lo) < 0.2
            }()
            if sameChgEnds && sameOdo && spanMs <= 30 * 60_000 {
                let d1 = b.soc - a.soc
                let d2 = b.soc - c.soc
                // 若中点 b 相对前后两点同向突跳 ≥1.5% 而前后两点接近，判定为数据源切换尖峰，直接滤除
                if (d1 * d2 > 0) && min(abs(d1), abs(d2)) >= 1.5 && abs(a.soc - c.soc) <= 2.0 {
                    continue
                }
                // 充电过程中偶发 1 帧 chg=0 抖动且前后均为 chg=1，直接滤除避免打断充电
                if a.chg == 1 && b.chg == 0 && c.chg == 1 && spanMs <= 10 * 60_000 {
                    continue
                }
            }
            out.append(b)
        }
        if let last = points.last {
            out.append(last)
        }
        return out
    }

    private static func integratePower(_ points: [CleanPoint]) -> (kwh: Double, coveredMs: Int64, avgW: Double?, peakW: Double?) {
        func powerOf(_ p: CleanPoint) -> Double? {
            if let w = p.w, (20.0...25_000.0).contains(abs(w)) { return abs(w) }
            if let v = p.v, let a = p.a {
                let calc = abs(v * a)
                if (20.0...25_000.0).contains(calc) { return calc }
            }
            return nil
        }

        var wh = 0.0
        var coveredMs: Int64 = 0
        var peakW: Double? = nil

        for p in points {
            if let w = powerOf(p) {
                peakW = max(peakW ?? 0, w)
            }
        }

        guard points.count >= 2 else {
            return (0, 0, peakW, peakW)
        }

        for i in 1..<points.count {
            let a = points[i - 1]
            let b = points[i]
            let dtMs = b.t - a.t
            guard dtMs > 0, dtMs <= maxPowerIntegrateGapMs else { continue }
            guard let wa = powerOf(a), let wb = powerOf(b) else { continue }
            let avg = (wa + wb) * 0.5
            wh += avg * (Double(dtMs) / 3_600_000.0)
            coveredMs += dtMs
        }
        let avgW: Double? = coveredMs > 0 ? (wh / (Double(coveredMs) / 3_600_000.0)) : peakW
        return (wh / 1000.0, coveredMs, avgW, peakW)
    }

    private static func normalizeOdo(_ rawOdo: Double, currentOdoKm: Double?) -> Double {
        guard rawOdo.isFinite, rawOdo > 0 else { return 0 }
        if let cur = currentOdoKm, cur > 10.0 {
            let asMeters = rawOdo / 1000.0
            return abs(asMeters - cur) <= abs(rawOdo - cur) ? asMeters : rawOdo
        }
        return rawOdo > 50_000.0 ? (rawOdo / 1000.0) : rawOdo
    }

    private static func round1(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }
}

/// 按车辆持久化的充放电台账、电池参数自同步与 App Group 灵动岛续航同步管理器
@MainActor
final class BatteryAndRangeStore: ObservableObject {
    static let shared = BatteryAndRangeStore()

    @Published private(set) var preferencesByVin: [String: VehicleBatteryPreferences] = [:]
    @Published private(set) var recordsByVin: [String: [NativeBatteryRecord]] = [:]
    private var lastBmsRecordAtByVin: [String: Int64] = [:]

    private let prefsPrefix = "zeehocoui.native.battery_prefs.v1."
    private let ledgerPrefix = "zeehocoui.native.ledger.v1."
    private let widgetRangePrefKey = "zeehocoui.ios.widget-range-pref.v1"
    private let retentionMs: Int64 = 31 * 24 * 60 * 60 * 1000

    private init() {}

    private func norm(_ vin: String) -> String {
        vin.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    /// 显式预热某辆车的电池设置与台账缓存（在数据刷新或切车时调用，避免 View.body 期间修改 @Published）
    func preload(for vin: String, accountId: String = "", ownerAccountId: String = "") {
        let key = norm(vin)
        guard !key.isEmpty else { return }
        if preferencesByVin[key] == nil {
            preferencesByVin[key] = loadPreferencesFromDisk(key: key, vin: vin, accountId: accountId, ownerAccountId: ownerAccountId)
        }
        if recordsByVin[key] == nil {
            let (list, migratedLegacy) = loadRecordsFromDisk(key: key, vin: vin, accountId: accountId, ownerAccountId: ownerAccountId)
            if migratedLegacy {
                persistRecords(list, for: key)
            } else {
                recordsByVin[key] = list
            }
        }
    }

    private func loadPreferencesFromDisk(key: String, vin: String, accountId: String, ownerAccountId: String) -> VehicleBatteryPreferences {
        var loaded = VehicleBatteryPreferences()
        if let data = UserDefaults.standard.data(forKey: prefsPrefix + key),
           var decoded = try? JSONDecoder().decode(VehicleBatteryPreferences.self, from: data) {
            // 自动自愈旧版本因 ANT 化学体系误判导致的 20S 误写 64V 异常（仅在用户未手动锁定时恢复为 72V 三元锂）
            if !decoded.userLockedNominalVoltage
                && decoded.autoSyncedFromBms
                && decoded.seriesCells == 20
                && abs(decoded.nominalVoltageV - 64.0) < 0.25 {
                decoded.nominalVoltageV = 72.0
                decoded.chemistry = "三元锂"
            }
            loaded = decoded
        } else {
            // 兼容读取旧版 KMP zeehocoui.ios.battery_spec.v2.* 与 range_pref.v2.*
            let legacyScope = "[\"\(accountId)\",\"\(ownerAccountId.isEmpty ? accountId : ownerAccountId)\",\"\(vin)\"]"
            if let specStr = UserDefaults.standard.string(forKey: "zeehocoui.ios.battery_spec.v2.\(legacyScope)")
                ?? UserDefaults.standard.string(forKey: "zeehocoui.ios.battery_spec.v1.\(key)"),
               let specData = specStr.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: specData) as? [String: Any] {
                if let v = JSONValue.double(obj["v"]), v > 10 { loaded.nominalVoltageV = v }
                if let ah = JSONValue.double(obj["ah"]), ah > 5 { loaded.capacityAh = ah }
                if let cells = JSONValue.int(obj["cells"]), (4...40).contains(cells) { loaded.seriesCells = cells }
                if let dual = JSONValue.bool(obj["dual"]) { loaded.dualBatteryDisplay = dual }
            }
            if let chargeStr = UserDefaults.standard.string(forKey: "zeehocoui.ios.charge_time_pref.v1.\(legacyScope)"),
               let cData = chargeStr.data(using: .utf8),
               let cObj = try? JSONSerialization.jsonObject(with: cData) as? [String: Any] {
                if let en = JSONValue.bool(cObj["enabled"]) { loaded.chargeCorrectionEnabled = en }
                if let sc = JSONValue.double(cObj["scale"]), (0.5...2.0).contains(sc) { loaded.chargeTimeScale = sc }
            }
        }
        return loaded
    }

    /// 纯只读获取电池设置（绝不在 SwiftUI View.body 渲染期修改 @Published）
    func preferences(for vin: String, accountId: String = "", ownerAccountId: String = "") -> VehicleBatteryPreferences {
        let key = norm(vin)
        if let cached = preferencesByVin[key] { return cached }
        return loadPreferencesFromDisk(key: key, vin: vin, accountId: accountId, ownerAccountId: ownerAccountId)
    }

    func savePreferences(_ prefs: VehicleBatteryPreferences, for vin: String, currentEstimate: ZLinkRangeEstimateResult? = nil) {
        let key = norm(vin)
        guard !key.isEmpty else { return }
        preferencesByVin[key] = prefs
        if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: prefsPrefix + key)
        }
        syncWidgetRangePreference(vin: key, prefs: prefs, estimate: currentEstimate)
    }

    /// 清空指定车辆的手动电池参数，恢复 AE3 Pro 72V 70Ah 默认值
    func clearBatteryParameters(for vin: String) {
        var fresh = VehicleBatteryPreferences()
        fresh.rangeMode = preferences(for: vin).rangeMode
        savePreferences(fresh, for: vin, currentEstimate: nil)
    }

    /// 连接蓝牙保护板（如 ANT~BLE24EKCB-3A8L）获取到真实串数与总容量后，初次自动同步并持久化；
    /// 已同步过的同一块电池或用户手动编辑/保存过的额定电压绝不再被反复覆写跳变！
    func autoOverwriteFromLiveBmsIfNeeded(
        vin: String,
        cellCount: Int,
        totalCapacityAh: Double,
        chemistryName: String,
        liveVoltageV: Double
    ) {
        let key = norm(vin)
        guard !key.isEmpty, (4...40).contains(cellCount), (5.0...400.0).contains(totalCapacityAh) else { return }
        let cellNominalV: Double = {
            if chemistryName.contains("铁锂") { return 3.2 }
            if chemistryName.contains("钛酸") { return 2.4 }
            // 20S 三元锂电摩标准铭牌电压 72V (3.6V/串)
            return 3.6
        }()
        let derivedNominalV = (Double(cellCount) * cellNominalV * 10.0).rounded() / 10.0
        let roundedAh = (totalCapacityAh * 10.0).rounded() / 10.0
        let signature = "\(cellCount)|\(String(format: "%.1f", roundedAh))"

        var cur = preferences(for: key)

        // 自动修复历史版本误将 20S 三元锂写成 64V 的持久化数据（并立即落盘）
        let rawStoredWas64V: Bool = {
            guard let data = UserDefaults.standard.data(forKey: prefsPrefix + key),
                  let raw = try? JSONDecoder().decode(VehicleBatteryPreferences.self, from: data) else { return false }
            return !raw.userLockedNominalVoltage && raw.seriesCells == 20 && abs(raw.nominalVoltageV - 64.0) < 0.25
        }()
        let needsHeal64V = !cur.userLockedNominalVoltage
            && cellCount == 20
            && chemistryName == "三元锂"
            && (abs(cur.nominalVoltageV - 64.0) < 0.25 || rawStoredWas64V)

        // 若同一块电池已同步过且不需要修复 64V 误判，直接返回，绝不覆写用户额定电压
        if cur.autoSyncedFromBms && cur.bmsSyncedSignature == signature && !needsHeal64V {
            return
        }

        var changed = false
        if needsHeal64V {
            cur.nominalVoltageV = 72.0
            changed = true
        } else if !cur.userLockedNominalVoltage && !cur.autoSyncedFromBms && abs(cur.nominalVoltageV - derivedNominalV) >= 0.2 {
            cur.nominalVoltageV = derivedNominalV
            changed = true
        }
        if !cur.userLockedNominalVoltage && abs(cur.capacityAh - roundedAh) >= 0.2 {
            cur.capacityAh = roundedAh
            changed = true
        }
        if cur.seriesCells != cellCount {
            cur.seriesCells = cellCount
            changed = true
        }
        if !chemistryName.isEmpty && cur.chemistry != chemistryName {
            cur.chemistry = chemistryName
            changed = true
        }
        if !cur.autoSyncedFromBms || cur.bmsSyncedSignature != signature {
            cur.autoSyncedFromBms = true
            cur.bmsSyncedSignature = signature
            changed = true
        }
        guard changed else { return }

        savePreferences(cur, for: key)
        DiagnosticsStore.log("BMS", "已按保护板同步并锁定电池规格：\(cellCount)串(\(chemistryName)) · \(cur.nominalVoltageV)V × \(roundedAh)Ah", level: .ok)
    }

    private func loadRecordsFromDisk(key: String, vin: String, accountId: String, ownerAccountId: String) -> ([NativeBatteryRecord], Bool) {
        if let data = UserDefaults.standard.data(forKey: ledgerPrefix + key),
           let decoded = try? JSONDecoder().decode([NativeBatteryRecord].self, from: data) {
            return (decoded, false)
        }
        // 无缝迁移旧版 KMP zeehocoui.ios.ledger.v2.* 历史记录
        var list: [NativeBatteryRecord] = []
        let legacyScope = "[\"\(accountId)\",\"\(ownerAccountId.isEmpty ? accountId : ownerAccountId)\",\"\(vin)\"]"
        if let raw = UserDefaults.standard.string(forKey: "zeehocoui.ios.ledger.v2.\(legacyScope)"),
           let data = raw.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for row in arr {
                guard let t = (row["t"] as? NSNumber)?.int64Value,
                      let soc = JSONValue.double(row["soc"]) else { continue }
                list.append(NativeBatteryRecord(
                    t: t,
                    v: JSONValue.double(row["v"]),
                    a: JSONValue.double(row["a"]),
                    w: JSONValue.double(row["w"]),
                    soc: soc,
                    temp: JSONValue.double(row["temp"]),
                    chg: JSONValue.int(row["chg"]) ?? 0,
                    odo: JSONValue.double(row["odo"]) ?? 0
                ))
            }
            return (list, !list.isEmpty)
        }
        return (list, false)
    }

    /// 纯只读获取台账记录（绝不在 SwiftUI View.body 渲染期修改 @Published 或落盘）
    func records(for vin: String, accountId: String = "", ownerAccountId: String = "") -> [NativeBatteryRecord] {
        let key = norm(vin)
        if let cached = recordsByVin[key] { return cached }
        return loadRecordsFromDisk(key: key, vin: vin, accountId: accountId, ownerAccountId: ownerAccountId).0
    }

    /// 导入旧版迁移遥测点
    func importMigratedPoints(_ points: [LegacyCouiSnapshotMigrator.MigratedTelemetryPoint]) {
        guard !points.isEmpty else { return }
        let grouped = Dictionary(grouping: points) { norm($0.vin) }
        for (vinKey, pts) in grouped where !vinKey.isEmpty {
            var cur = records(for: vinKey)
            let existingTimes = Set(cur.map(\.t))
            var added = 0
            for p in pts where !existingTimes.contains(p.timeMs) {
                guard let soc = p.soc, (0.0...100.0).contains(soc) else { continue }
                cur.append(NativeBatteryRecord(t: p.timeMs, v: p.voltage, a: nil, w: nil, soc: soc, temp: p.tempC, chg: 0, odo: 0))
                added += 1
            }
            if added > 0 {
                persistRecords(cur, for: vinKey)
            }
        }
    }

    /// 吸收小组件后台独立刷新的 App Group 采样（zeehocoui.ios.widget-history.v1）
    func importWidgetAppGroupSamples(for vin: String, expectedOwnerID: String) {
        let key = norm(vin)
        guard !key.isEmpty, !expectedOwnerID.isEmpty,
              let groupDefaults = UserDefaults(suiteName: AppGroup.current()),
              let data = groupDefaults.data(forKey: "zeehocoui.ios.widget-history.v1"),
              let samples = try? JSONDecoder().decode([WidgetHistorySample].self, from: data) else { return }

        var cur = records(for: key)
        let existingTimes = Set(cur.map(\.t))
        var dirty = false
        for s in samples where s.ownerID == expectedOwnerID && !existingTimes.contains(s.sampledAt) {
            guard let soc = s.socPercent, (0.0...100.0).contains(soc) else { continue }
            cur.append(NativeBatteryRecord(
                t: s.sampledAt,
                v: s.voltage,
                a: s.current,
                w: s.power,
                soc: soc,
                temp: nil,
                chg: s.chargeState,
                odo: s.totalMileKm ?? 0
            ))
            dirty = true
        }
        if dirty {
            persistRecords(cur, for: key)
        }
    }

    /// 记录一次前台/后台实时车况 + BMS 读数到本机自学习台账（统一物理正负号并消除 BMS/云端交替抖动）
    func recordObservation(vehicle: Vehicle, battery: BatteryStatus?, liveBms: ExternalBmsLiveReading?) {
        let key = norm(vehicle.vinNo)
        guard !key.isEmpty else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        // 若近 90 秒内刚写入过蓝牙 BMS 精准读数，且车辆未移动，禁止云端整数轮询覆盖打点（彻底杜绝 53% ↔ 50% 锯齿假放电）
        var list = records(for: key, accountId: vehicle.ownerAccountId, ownerAccountId: vehicle.ownerAccountId)
        if liveBms == nil,
           let lastBmsAt = lastBmsRecordAtByVin[key],
           nowMs - lastBmsAt < 90_000,
           let last = list.last,
           abs(last.odo - vehicle.totalMileageKm) < 0.1 {
            return
        }

        let soc = liveBms.map(\.socDouble) ?? battery?.soc.map(Double.init) ?? Double(vehicle.soc)
        let voltage = liveBms?.voltageV ?? battery?.voltage ?? vehicle.voltage
        let rawCurrent = liveBms?.currentA ?? battery?.current ?? vehicle.current
        let rawPower = liveBms.map { Double($0.powerW) } ?? battery?.powerW ?? vehicle.powerW
        let temp = liveBms?.maxTempC ?? battery?.tempC ?? vehicle.batteryTempC
        let chg: Int = {
            if let bms = liveBms {
                if bms.isCharging { return 1 }
                if bms.isDischarging { return 0 }
            }
            if battery?.isCharging == true || vehicle.isCharging { return 1 }
            return vehicle.chargeStateCode
        }()

        // 统一物理符号口径：充电为正（+A / +W），放电为负（-A / -W），静置保持 0
        let normalizedCurrent: Double? = rawCurrent.map { c in
            let mag = abs(c)
            if mag < 0.15 { return 0 }
            return chg == 1 ? mag : -mag
        }
        let normalizedPower: Double? = rawPower.map { p in
            let mag = abs(p)
            if mag < 10.0 { return 0 }
            return chg == 1 ? mag : -mag
        }

        if let last = list.last {
            let dt = nowMs - last.t
            let sameSoc = abs(last.soc - soc) < 0.3
            let sameChg = last.chg == chg
            let sameOdo = abs(last.odo - vehicle.totalMileageKm) < 0.1
            // 当车停着没动且电量变化不足 0.3% 时 3 分钟内去重，避免 BMS 静态 ±0.1% 抖动写爆磁盘
            if dt < 180_000 && sameSoc && sameChg && sameOdo {
                return
            }
            // 若刚骑行移动了 >=0.1km 或电量明显变化 >=0.3%，即使间隔短也立即记录以实时学习续航
            if dt < 15_000 && sameOdo && sameChg && abs(last.soc - soc) < 0.5 {
                return
            }
        }
        list.append(NativeBatteryRecord(
            t: nowMs,
            v: voltage,
            a: normalizedCurrent,
            w: normalizedPower,
            soc: soc,
            temp: temp,
            chg: chg,
            odo: vehicle.totalMileageKm
        ))
        if liveBms != nil {
            lastBmsRecordAtByVin[key] = nowMs
        }
        persistRecords(list, for: key)
    }

    /// 清空指定车辆的本地充放电台账记录（供用户手动重置旧版脏采样）
    func clearRecords(for vin: String) {
        let key = norm(vin)
        guard !key.isEmpty else { return }
        recordsByVin[key] = []
        lastBmsRecordAtByVin.removeValue(forKey: key)
        UserDefaults.standard.removeObject(forKey: ledgerPrefix + key)
    }

    /// 将当前车辆的「续航来源 + 满电里程基准」同步写入 App Group，保证灵动岛与桌面小组件独立刷新时口径 100% 一致！
    func syncWidgetRangePreference(vin: String, prefs: VehicleBatteryPreferences, estimate: ZLinkRangeEstimateResult?) {
        let key = norm(vin)
        guard !key.isEmpty,
              let groupDefaults = UserDefaults(suiteName: AppGroup.current()) else { return }
        let fullKm: Double? = {
            switch prefs.rangeMode {
            case .vehicle:
                return nil
            case .custom:
                return prefs.customFullRangeKm
            case .estimated:
                return estimate?.fullKm ?? (prefs.ratedWh / 42.0)
            }
        }()
        var payload: [String: Any] = [
            "vin": key,
            "mode": prefs.rangeMode.rawValue,
        ]
        if let f = fullKm, f.isFinite, f >= 10 {
            payload["fullKm"] = f
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            groupDefaults.set(text, forKey: widgetRangePrefKey)
            groupDefaults.synchronize()
        }
    }

    private func persistRecords(_ rows: [NativeBatteryRecord], for vinKey: String) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let trimmed = rows
            .filter { $0.t >= nowMs - retentionMs }
            .sorted { $0.t < $1.t }
            .suffix(4000)
        let finalRows = Array(trimmed)
        recordsByVin[vinKey] = finalRows
        if let data = try? JSONEncoder().encode(finalRows) {
            UserDefaults.standard.set(data, forKey: ledgerPrefix + vinKey)
        }
    }
}
