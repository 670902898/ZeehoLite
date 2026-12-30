package io.github.lswlc33.zeehocoui.platform

import io.github.lswlc33.zeehoshared.BatteryRecord
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Z-Link 同款充电时间自学习与修正引擎：
 * 1) 扫描本机历史充电记录，统计已覆盖校准的电量区间（0..100%）、实测充入效率（默认 100%）、
 *    以及是否已遇到并学习了 85% 以上的恒压涓流降功率段（CV 段）；
 * 2) 按电池额定总能量（kWh）+ 实时充电功率（W）+ 恒流/恒压分段特性推算真实剩余充电时间，
 *    再乘以用户可调的时间校准倍率（×0.50 ~ ×2.00，默认 ×1.00）。
 */
public data class ZLinkChargeCalibration(
    val calibratedSpanPct: Int = 0,
    val efficiencyPct: Int? = null,
    val hasCvCurve: Boolean = false,
    val cvSlowdownFactor: Double = DEFAULT_CV_SLOWDOWN,
    val sampleMinutes: Double = 0.0,
) {
    public companion object {
        public const val CV_THRESHOLD_SOC: Double = 85.0
        public const val DEFAULT_CV_SLOWDOWN: Double = 1.65
    }
}

public data class ZLinkChargeEta(
    val remainingMinutes: Double,
    val finishAtMs: Long,
    val ratePerHour: Double,
    val usedCorrection: Boolean,
)

public object ZLinkChargeTimeLearner {
    private const val MAX_STEP_GAP_MS = 15L * 60_000L
    private const val MIN_POWER_W = 20.0
    private const val MAX_POWER_W = 25_000.0

    /** 从本机历史充电台账学习电量区间覆盖度、恒流充入效率与 85%+ 恒压段减速系数。 */
    public fun calibrate(
        records: List<BatteryRecord>,
        batteryTotalWh: Double?,
        nowMs: Long,
    ): ZLinkChargeCalibration {
        val charging = records
            .filter { it.state == 1 && it.soc in 0..100 && it.t in 1..nowMs }
            .sortedBy { it.t }
        if (charging.size < 2) return ZLinkChargeCalibration()

        val coveredBuckets = BooleanArray(100)
        var totalMinutes = 0.0
        var ccWh = 0.0
        var ccSoc = 0.0
        var ccTimeHours = 0.0
        var cvSoc = 0.0
        var cvTimeHours = 0.0

        for (i in 1 until charging.size) {
            val prev = charging[i - 1]
            val cur = charging[i]
            val dtMs = cur.t - prev.t
            if (dtMs !in 1_000L..MAX_STEP_GAP_MS) continue
            val dSoc = cur.soc - prev.soc
            if (dSoc < 0) continue

            val dtHours = dtMs / 3_600_000.0
            totalMinutes += dtMs / 60_000.0
            val lo = prev.soc.coerceIn(0, 99)
            val hi = cur.soc.coerceIn(0, 99)
            for (b in lo..hi) coveredBuckets[b] = true

            val avgPower = averagePowerW(prev, cur)
            if (dSoc > 0) {
                val midSoc = (prev.soc + cur.soc) * 0.5
                if (midSoc < ZLinkChargeCalibration.CV_THRESHOLD_SOC) {
                    ccSoc += dSoc.toDouble()
                    ccTimeHours += dtHours
                    if (avgPower != null) ccWh += avgPower * dtHours
                } else {
                    cvSoc += dSoc.toDouble()
                    cvTimeHours += dtHours
                }
            }
        }

        val spanPct = coveredBuckets.count { it }.coerceIn(0, 100)
        val effPct: Int? = if (batteryTotalWh != null && batteryTotalWh in 300.0..20_000.0 && ccSoc >= 5.0 && ccWh > 5.0) {
            val theoreticalWh = batteryTotalWh * (ccSoc / 100.0)
            if (theoreticalWh > 1.0) {
                ((ccWh / theoreticalWh) * 100.0).roundToInt().coerceIn(70, 135)
            } else null
        } else null

        val hasCv = cvSoc >= 4.0 && cvTimeHours > 0.05
        val cvFactor = if (hasCv && ccSoc >= 8.0 && ccTimeHours > 0.05) {
            val ccRate = ccSoc / ccTimeHours
            val cvRate = cvSoc / cvTimeHours
            if (cvRate > 0.1 && ccRate > 0.1) (ccRate / cvRate).coerceIn(1.10, 3.20)
            else ZLinkChargeCalibration.DEFAULT_CV_SLOWDOWN
        } else ZLinkChargeCalibration.DEFAULT_CV_SLOWDOWN

        return ZLinkChargeCalibration(
            calibratedSpanPct = spanPct,
            efficiencyPct = effPct,
            hasCvCurve = hasCv,
            cvSlowdownFactor = cvFactor,
            sampleMinutes = totalMinutes,
        )
    }

    /**
     * 计算剩余充电时间与预计充满时刻：
     * - 开启修正时：优先结合电池额定总能量 Wh、实时功率 W、充入效率与 85% 恒压段曲线分两段积分，再乘以用户倍率 scale；
     * - 关闭修正或无功率/无能量时：保留原生估算分钟数并乘以用户倍率 scale。
     */
    public fun estimateEta(
        currentSoc: Double?,
        currentPowerW: Double?,
        batteryTotalWh: Double?,
        calibration: ZLinkChargeCalibration,
        correctionEnabled: Boolean,
        scale: Double,
        fallbackMinutes: Double?,
        nowMs: Long,
    ): ZLinkChargeEta? {
        val safeScale = scale.takeIf { it.isFinite() && it in 0.5..2.0 } ?: 1.0
        val soc = currentSoc?.takeIf { it.isFinite() && it in 0.0..100.0 }
        if (soc != null && soc >= 99.5) {
            return ZLinkChargeEta(0.0, nowMs, 0.0, correctionEnabled)
        }

        val power = currentPowerW?.takeIf { it.isFinite() }?.let { abs(it) }
            ?.takeIf { it in MIN_POWER_W..MAX_POWER_W }

        val rawMinutes: Double? = if (
            correctionEnabled &&
            soc != null &&
            power != null &&
            batteryTotalWh != null &&
            batteryTotalWh in 300.0..20_000.0
        ) {
            val effRatio = ((calibration.efficiencyPct ?: 105) / 100.0).coerceIn(0.70, 1.35)
            val cvEdge = ZLinkChargeCalibration.CV_THRESHOLD_SOC
            val ccRemainSoc = max(0.0, min(cvEdge, 100.0) - soc)
            val cvRemainSoc = max(0.0, 100.0 - max(soc, cvEdge))
            val ccHours = if (ccRemainSoc > 0.0) {
                (batteryTotalWh * (ccRemainSoc / 100.0) * effRatio) / power
            } else 0.0
            val cvHours = if (cvRemainSoc > 0.0) {
                // 若当前已处于 85% 以上的恒压尾段，实时功率本身已在下降，减速系数按剩余比例温和衰减，避免重复放大
                val factor = if (soc >= cvEdge) {
                    1.0 + (calibration.cvSlowdownFactor - 1.0) * 0.45
                } else {
                    calibration.cvSlowdownFactor
                }
                (batteryTotalWh * (cvRemainSoc / 100.0) * effRatio * factor) / power
            } else 0.0
            ((ccHours + cvHours) * 60.0).takeIf { it.isFinite() && it in 1.0..1440.0 }
        } else {
            fallbackMinutes?.takeIf { it.isFinite() && it > 0.0 }
        }

        val adjusted = rawMinutes?.times(safeScale)?.coerceIn(1.0, 1440.0) ?: return null
        val remainingSoc = soc?.let { max(0.0, 100.0 - it) } ?: 0.0
        val ratePerHour = if (adjusted > 0.0 && remainingSoc > 0.0) {
            (remainingSoc / (adjusted / 60.0)).coerceIn(0.1, 200.0)
        } else 0.0
        return ZLinkChargeEta(
            remainingMinutes = adjusted,
            finishAtMs = nowMs + (adjusted * 60_000.0).toLong(),
            ratePerHour = ratePerHour,
            usedCorrection = correctionEnabled,
        )
    }

    private fun averagePowerW(a: BatteryRecord, b: BatteryRecord): Double? {
        fun single(r: BatteryRecord): Double? {
            val w = r.w.takeIf { it.isFinite() && abs(it) in MIN_POWER_W..MAX_POWER_W }?.let(::abs)
            if (w != null) return w
            if (r.v.isFinite() && r.a.isFinite() && r.v in 10.0..200.0) {
                return abs(r.v * r.a).takeIf { it in MIN_POWER_W..MAX_POWER_W }
            }
            return null
        }
        val list = listOfNotNull(single(a), single(b))
        return if (list.isNotEmpty()) list.sum() / list.size else null
    }
}
