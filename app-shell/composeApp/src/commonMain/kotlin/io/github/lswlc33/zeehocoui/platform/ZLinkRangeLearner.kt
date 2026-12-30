package io.github.lswlc33.zeehocoui.platform

import io.github.lswlc33.zeehoshared.BatteryRecord
import kotlin.math.exp
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min

/**
 * Z-Link 风格软件估算里程自学习引擎（RangeLearner）：
 * 1) 从连续骑行/静置采样中切分真实放电段（遇充电或 SOC 回升自动封段，不混入充电）；
 * 2) 独立统计停车静置自耗率（%/天），从骑行掉电里扣除长时间停放自耗，避免停几天把满电续航拉低；
 * 3) 按 14 天半衰期指数衰减 + 放电深度置信度加权中位数，对异常单段做 [0.55x, 1.45x] 截断后加权平均；
 * 4) 冷启动阶段（累计实跑掉电 < 30%）与电池铭牌/车机参考满电续航平滑融合，防止前几公里数值乱跳。
 */
public data class ZLinkRangeEstimate(
    val fullKm: Double?,
    val remainingKm: Double?,
    val basis: String,
    val reason: String,
    val segmentCount: Int = 0,
    val totalLearnedSocDrop: Double = 0.0,
    val standbyRatePctPerDay: Double = 0.0,
    val daysSinceCharge: Int? = null,
    val drivenKmSinceCharge: Double? = null,
    val usedSocSinceCharge: Double? = null,
    val kmPerTenPercent: Double? = null,
    val lowReserve: Boolean = false,
    val depleted: Boolean = false,
)

public object ZLinkRangeLearner {
    private const val RESERVE_SOC = 5.0
    private const val MIN_SEGMENT_KM = 2.5
    private const val MIN_SEGMENT_DSOC = 5.0
    private const val MAX_SEGMENT_GAP_MS = 48L * 3_600_000L
    private const val MAX_REALISTIC_SPEED_KPH = 135.0
    private const val MIN_FULL_RANGE_KM = 20.0
    private const val MAX_FULL_RANGE_KM = 320.0
    private const val HALF_LIFE_DAYS = 14.0
    private const val COLD_START_FULL_WEIGHT_DSOC = 60.0
    // 极核电摩（如 AE3 Pro 72V）城市实跑基准能耗约 42 Wh/km（72V70Ah ≈ 120 km 满电），避免偏低的 32 Wh/km 虚高
    private const val DEFAULT_WH_PER_KM = 42.0
    private const val MIN_STANDBY_HOURS = 4.0
    private const val MAX_STANDBY_PCT_PER_DAY = 5.0

    /** 统一扣除 5% 预留底电（与「预留 5% 底电，请及时充电」及 CouiRangePolicy.usable 严格一致）。 */
    public fun usableSoc(soc: Double): Double = max(soc - RESERVE_SOC, 0.0)

    internal data class Sample(
        val timeMs: Long,
        val odometerKm: Double,
        val soc: Double,
        val charging: Boolean,
    )

    private data class Segment(
        val startMs: Long,
        val endMs: Long,
        val dKm: Double,
        val rawDSoc: Double,
        val parkedHours: Double,
    )

    private data class StandbySample(
        val endMs: Long,
        val hours: Double,
        val dSoc: Double,
    )

    public fun estimate(
        records: List<BatteryRecord>,
        currentSoc: Double?,
        currentOdometerKm: Double?,
        isCharging: Boolean,
        apiReportedRangeKm: Double?,
        batteryTotalWh: Double?,
        tireFactor: Double = 1.0,
        nowMs: Long,
    ): ZLinkRangeEstimate {
        val soc = currentSoc?.takeIf { it.isFinite() && it in 0.0..100.0 }
            ?: return ZLinkRangeEstimate(null, null, basis = "dynamic", reason = "no-reading")
        val factor = tireFactor.takeIf { it.isFinite() && it in 0.8..1.3 } ?: 1.0
        val lowReserve = soc > 0.0 && soc <= 5.0
        val depleted = soc <= 0.0

        // 1. 整理按时间升序排列的有效里程+电量采样点（台账 + 当前实时读数）
        val samples = buildList {
            for (r in records) {
                if (r.t <= 0L || r.t > nowMs + 60_000L) continue
                if (r.soc !in 0..100) continue
                if (r.odo < 0) continue
                // BatteryRecord.odo 在台账里以米存储（若旧样本 < 50000 可能是 km，统一按 > 100000 或结合当前里程判断）
                val odoKm = normalizeOdoKm(r.odo.toDouble(), currentOdometerKm) * factor
                add(Sample(r.t, odoKm, r.soc.toDouble(), r.state == 1))
            }
            if (currentOdometerKm != null && currentOdometerKm.isFinite() && currentOdometerKm >= 0.0) {
                val curKm = currentOdometerKm * factor
                val last = lastOrNull()
                if (last == null || nowMs > last.timeMs) {
                    add(Sample(nowMs, curKm, soc, isCharging))
                }
            }
        }.sortedBy { it.timeMs }

        // 2. 切分有效放电骑行段 + 停车静置自耗样本 + 最近一次充电后已跑统计
        val segments = mutableListOf<Segment>()
        val standbySamples = mutableListOf<StandbySample>()

        var segStart: Sample? = null
        var segLast: Sample? = null
        var segParkedHours = 0.0
        var lastChargeEnd: Sample? = null

        fun flushSegment() {
            val s0 = segStart
            val s1 = segLast
            segStart = null
            segLast = null
            val parked = segParkedHours
            segParkedHours = 0.0
            if (s0 == null || s1 == null || s1.timeMs <= s0.timeMs) return
            val dKm = s1.odometerKm - s0.odometerKm
            val dSoc = s0.soc - s1.soc
            if (dKm >= MIN_SEGMENT_KM && dSoc >= MIN_SEGMENT_DSOC) {
                val hours = (s1.timeMs - s0.timeMs) / 3_600_000.0
                if (hours > 0.0 && dKm / hours <= MAX_REALISTIC_SPEED_KPH) {
                    segments += Segment(s0.timeMs, s1.timeMs, dKm, dSoc, parked)
                }
            }
        }

        for (s in samples) {
            if (s.charging) {
                flushSegment()
                lastChargeEnd = s
                continue
            }
            val prev = segLast
            if (prev == null) {
                segStart = s
                segLast = s
                segParkedHours = 0.0
                continue
            }
            val dtMs = s.timeMs - prev.timeMs
            if (dtMs <= 0L) continue
            val dKmStep = s.odometerKm - prev.odometerKm
            val dSocStep = prev.soc - s.soc

            // 电量明显回升（≥ 2%）视为经历过一次未捕获的充电，封段并更新上次充电锚点
            if (dSocStep <= -2.0 || dKmStep < -0.5) {
                flushSegment()
                if (dSocStep <= -2.0) lastChargeEnd = s
                segStart = s
                segLast = s
                segParkedHours = 0.0
                continue
            }

            // 停车静置自耗检测：里程未动且静置 ≥ 4 小时
            val stepHours = dtMs / 3_600_000.0
            if (dKmStep <= 0.05 && stepHours >= MIN_STANDBY_HOURS) {
                segParkedHours += stepHours
                if (dSocStep in 0.5..15.0) {
                    val pctPerDay = dSocStep / (stepHours / 24.0)
                    if (pctPerDay in 0.0..MAX_STANDBY_PCT_PER_DAY) {
                        standbySamples += StandbySample(s.timeMs, stepHours, dSocStep)
                    }
                }
            }

            // 间隔超过 48 小时切开为新段
            if (dtMs > MAX_SEGMENT_GAP_MS) {
                flushSegment()
                segStart = s
                segLast = s
                segParkedHours = 0.0
                continue
            }

            // 跳过明显瞬时异常高速跳变
            if (dKmStep > 0.5 && stepHours > 0.0 && dKmStep / stepHours > MAX_REALISTIC_SPEED_KPH) {
                flushSegment()
                segStart = s
                segLast = s
                segParkedHours = 0.0
                continue
            }

            segLast = s
            val accKm = s.odometerKm - (segStart?.odometerKm ?: s.odometerKm)
            val accSoc = (segStart?.soc ?: s.soc) - s.soc
            // 累计满 10% 掉电且 ≥ 4 km 即落盘一个独立学习段，兼顾整数 SOC 精度与近期路况灵敏度
            if (accSoc >= 10.0 && accKm >= 4.0) {
                flushSegment()
                segStart = s
                segLast = s
                segParkedHours = 0.0
            }
        }
        flushSegment()

        // 3. 计算静置自耗率（%/天）
        val standbyRate = computeStandbyRatePctPerDay(standbySamples, nowMs)

        // 4. 从所有学习段聚合鲁棒满电续航（14 天半衰期 + 深度置信度 + Winsorize 抗离群）
        var totalLearnedDSoc = 0.0
        val weightedFullRanges = mutableListOf<Pair<Double, Double>>()
        for (seg in segments) {
            val standbyDrop = standbyRate * (seg.parkedHours / 24.0)
            // 最多扣除原掉电的 50%，防止极长停放过度扣减
            val netDSoc = max(seg.rawDSoc * 0.5, seg.rawDSoc - standbyDrop)
            if (netDSoc < MIN_SEGMENT_DSOC) continue
            val fullKm = (seg.dKm / netDSoc) * 100.0
            if (fullKm !in MIN_FULL_RANGE_KM..MAX_FULL_RANGE_KM) continue

            val ageDays = max(0.0, (nowMs - seg.endMs) / 86_400_000.0)
            val timeWeight = exp(-ln(2.0) * ageDays / HALF_LIFE_DAYS)
            val depthWeight = min(1.0, netDSoc / 15.0).coerceAtLeast(0.25)
            weightedFullRanges += fullKm to (timeWeight * depthWeight)
            totalLearnedDSoc += netDSoc
        }

        val learnedFullKm: Double? = if (weightedFullRanges.isNotEmpty()) {
            val center = weightedMedian(weightedFullRanges)
            val lo = center * 0.65
            val hi = center * 1.35
            var wSum = 0.0
            var vSum = 0.0
            for ((v, w) in weightedFullRanges) {
                wSum += w
                vSum += v.coerceIn(lo, hi) * w
            }
            if (wSum > 0.0) (vSum / wSum).takeIf { it.isFinite() && it in MIN_FULL_RANGE_KM..MAX_FULL_RANGE_KM } else null
        } else null

        // 5. 冷启动参考满电续航（铭牌/BMS 真实总能量 Wh / 42 Wh/km 优先，其次车机上报值按可用 SOC 反推）
        val usable = usableSoc(soc)
        val simpleAnchorKm: Double? = when {
            batteryTotalWh != null && batteryTotalWh.isFinite() && batteryTotalWh in 300.0..20_000.0 ->
                (batteryTotalWh / DEFAULT_WH_PER_KM).coerceIn(MIN_FULL_RANGE_KM, MAX_FULL_RANGE_KM)
            apiReportedRangeKm != null && apiReportedRangeKm.isFinite() && apiReportedRangeKm > 0.0 && usable >= 10.0 ->
                (apiReportedRangeKm / (usable / 100.0)).coerceIn(MIN_FULL_RANGE_KM, MAX_FULL_RANGE_KM)
            else -> null
        }

        // 6. 冷启动平滑融合：累计学满 60% 真实掉电后 100% 采用实跑自学习结果；前期按实跑深度平滑收敛
        val finalFullKm: Double? = when {
            learnedFullKm != null && simpleAnchorKm != null && totalLearnedDSoc < COLD_START_FULL_WEIGHT_DSOC -> {
                val alpha = (totalLearnedDSoc / COLD_START_FULL_WEIGHT_DSOC).coerceIn(0.10, 1.0)
                learnedFullKm * alpha + simpleAnchorKm * (1.0 - alpha)
            }
            learnedFullKm != null -> learnedFullKm
            else -> simpleAnchorKm
        }

        // 7. 最近一次充电至今的已跑里程与掉电统计
        val sinceAnchor = lastChargeEnd
        val daysSinceCharge = sinceAnchor?.let { max(0, ((nowMs - it.timeMs) / 86_400_000L).toInt()) }
        val curKmScaled = currentOdometerKm?.takeIf { it.isFinite() && it >= 0.0 }?.times(factor)
        val drivenSince = if (sinceAnchor != null && curKmScaled != null && curKmScaled >= sinceAnchor.odometerKm) {
            round1(curKmScaled - sinceAnchor.odometerKm)
        } else null
        val usedSince = if (sinceAnchor != null && !isCharging && sinceAnchor.soc >= soc) {
            round1(sinceAnchor.soc - soc)
        } else null
        val kmPer10 = finalFullKm?.let { round1(it / 10.0) }

        if (finalFullKm == null) {
            return ZLinkRangeEstimate(
                fullKm = null,
                remainingKm = apiReportedRangeKm?.takeIf { it.isFinite() && it >= 0.0 }?.let(::round1),
                basis = "dynamic",
                reason = "no-history",
                standbyRatePctPerDay = round1(standbyRate),
                daysSinceCharge = daysSinceCharge,
                drivenKmSinceCharge = drivenSince,
                usedSocSinceCharge = usedSince,
                lowReserve = lowReserve,
                depleted = depleted,
            )
        }

        val remainingKm = round1(finalFullKm * usable / 100.0)
        return ZLinkRangeEstimate(
            fullKm = round1(finalFullKm),
            remainingKm = remainingKm,
            basis = if (learnedFullKm != null) "dynamic" else "current",
            reason = "",
            segmentCount = segments.size,
            totalLearnedSocDrop = round1(totalLearnedDSoc),
            standbyRatePctPerDay = round1(standbyRate),
            daysSinceCharge = daysSinceCharge,
            drivenKmSinceCharge = drivenSince,
            usedSocSinceCharge = usedSince,
            kmPerTenPercent = kmPer10,
            lowReserve = lowReserve,
            depleted = depleted,
        )
    }

    private fun normalizeOdoKm(rawOdo: Double, currentOdoKm: Double?): Double {
        if (rawOdo <= 0.0) return 0.0
        // BatteryRecord.odo 标准单位为米（例如 4792 km -> 4792000）
        if (currentOdoKm != null && currentOdoKm > 10.0) {
            val asMetersKm = rawOdo / 1000.0
            val diffMeters = kotlin.math.abs(asMetersKm - currentOdoKm)
            val diffKm = kotlin.math.abs(rawOdo - currentOdoKm)
            return if (diffMeters <= diffKm) asMetersKm else rawOdo
        }
        return if (rawOdo > 50_000.0) rawOdo / 1000.0 else rawOdo
    }

    private fun computeStandbyRatePctPerDay(samples: List<StandbySample>, nowMs: Long): Double {
        if (samples.isEmpty()) return 0.0
        val pairs = samples.map { s ->
            val pctPerDay = (s.dSoc / (s.hours / 24.0)).coerceIn(0.0, MAX_STANDBY_PCT_PER_DAY)
            val ageDays = max(0.0, (nowMs - s.endMs) / 86_400_000.0)
            pctPerDay to (exp(-ln(2.0) * ageDays / HALF_LIFE_DAYS) * min(1.0, s.hours / 24.0))
        }
        return weightedMedian(pairs).coerceIn(0.0, MAX_STANDBY_PCT_PER_DAY)
    }

    private fun weightedMedian(values: List<Pair<Double, Double>>): Double {
        val sorted = values.sortedBy { it.first }
        val totalWeight = sorted.sumOf { it.second }
        if (totalWeight <= 0.0) return sorted[sorted.size / 2].first
        var cumulative = 0.0
        for ((v, w) in sorted) {
            cumulative += w
            if (cumulative >= totalWeight * 0.5) return v
        }
        return sorted.last().first
    }

    private fun round1(value: Double): Double = floor(value * 10.0 + 0.5) / 10.0
}
