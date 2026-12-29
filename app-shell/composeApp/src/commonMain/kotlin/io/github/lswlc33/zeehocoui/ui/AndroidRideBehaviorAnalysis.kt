package io.github.lswlc33.zeehocoui.ui

import io.github.lswlc33.zeehocoui.data.AppState
import io.github.lswlc33.zeehocoui.data.number
import io.github.lswlc33.zeehocoui.data.text
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * 骑行驾驶行为轨迹分析引擎：
 * 参考 ZEENO RideAnalysis / SpeedHunter ZeehoRideFill 口径并针对 AE3 Pro 等城市电动摩托的
 * 短途高频弯道及车机 2~5 秒低频 GPS 采样做了物理阈值校准，离线补齐急加速 / 急刹车 / 压弯次数。
 *
 * 原则：服务端已经下发非零值时直接沿用原值，不覆盖车机 IMU 数据；
 * 仅在服务端为 0 或缺失时启用轨迹物理估算，并标记 estimated = true 供界面标注。
 */
internal data class RideBehaviorMetric(
    val count: Int,
    val estimated: Boolean,
)

internal data class RideBehaviorSummary(
    val accel: RideBehaviorMetric?,
    val brake: RideBehaviorMetric?,
    val bend: RideBehaviorMetric?,
) {
    val hasAnyEstimated: Boolean
        get() = accel?.estimated == true || brake?.estimated == true || bend?.estimated == true
}

internal object AndroidRideBehaviorAnalysis {
    // 急加速 / 急刹车速度与加速度物理阈值
    private const val SPEED_MIN_KMH = 15.0
    private const val ACCEL_MIN_MS2 = 1.20
    private const val ACCEL_MAX_MS2 = 5.0
    private const val EVENT_MERGE_SECONDS = 10.0
    private const val GAP_MAX_SECONDS = 25.0

    // 压弯航向平滑与累计转角阈值（适配城市电摩 0.3km+ 行程与车机 2~5s GPS 采样）
    private const val BEND_SPEED_MIN_KMH = 14.0
    private const val BEND_SPEED_MAX_KMH = 120.0
    private const val BEND_SEED_DEGREES = 6.0
    private const val BEND_STEP_MAX_DEGREES = 110.0
    private const val BEND_CUM_MIN_DEGREES = 35.0
    private const val BEND_CUM_CAP_DEGREES = 150.0
    private const val BEND_MIN_METERS = 250.0
    private const val BEND_SEGMENT_DIST_MIN_M = 4.0
    private const val BEND_MERGE_SECONDS = 8.0

    private const val EARTH_RADIUS_M = 6_371_000.0

    private data class Sample(
        val latitude: Double,
        val longitude: Double,
        val speedKmh: Double,
        val timeSec: Double,
    )

    private data class AccelHit(
        val timeSec: Double,
        val magnitude: Double,
    )

    private data class BendRun(
        var start: Int,
        var end: Int,
        var cumulative: Double,
        var sign: Int,
    )

    /** 分析单段行程：服务端已有非零值优先保留，缺失或为 0 时回退用轨迹估算。 */
    fun analyzeTrip(row: JsonObject): RideBehaviorSummary {
        val rawAccel = row.number("accelerationTimes", "accelerationTimesDay")?.takeIf { it >= 0.0 }
        val rawBrake = row.number("brakesTimes", "brakesTimesDay", "brakeTimes")?.takeIf { it >= 0.0 }
        val rawBend = row.number("bendingTimes", "bendingTimesDay", "bendTimes", "corneringTimes", "bendNum")?.takeIf { it >= 0.0 }

        val needEstimate = (rawAccel == null || rawAccel <= 0.0) ||
            (rawBrake == null || rawBrake <= 0.0) ||
            (rawBend == null || rawBend <= 0.0)
        val samples = if (needEstimate) extractSamples(row.text("trajectory")) else emptyList()

        val accel = resolveMetric(rawAccel, samples) { countAccelerations(it) }
        val brake = resolveMetric(rawBrake, samples) { countBrakes(it) }
        val bend = resolveMetric(rawBend, samples) { countBends(it) }
        return RideBehaviorSummary(accel = accel, brake = brake, bend = bend)
    }

    /** 收集状态缓存中属于指定月份（yyyy-MM）的所有已加载单段行程（含 trajectory）。 */
    fun collectCachedMonthTrips(state: AppState, month: String): List<JsonObject> {
        if (state.account == null || state.vehicle == null || month.length < 7) return emptyList()
        val prefix = month.take(7)
        val collected = LinkedHashMap<String, JsonObject>()
        state.responses.forEach { (key, reply) ->
            if (!reply.ok || (key != "ride_track" && !key.startsWith("ride_track/"))) return@forEach
            val days = (reply.data as? JsonArray) ?: (reply.obj()["data"] as? JsonArray) ?: return@forEach
            days.take(50).filterIsInstance<JsonObject>().forEach { day ->
                (day["historyList"] as? JsonArray).orEmpty().take(200).filterIsInstance<JsonObject>().forEach { trip ->
                    val startDate = androidRideDate(trip.text("startTime"))
                    if (startDate != null && startDate.startsWith(prefix)) {
                        val tripKey = androidRideTripKey(trip)
                        if (tripKey !in collected) collected[tripKey] = trip
                    }
                }
            }
        }
        return collected.values.toList()
    }

    /**
     * 汇总单日或多行记录的驾驶统计：
     * - 若主行（如 myRideInfo 日汇总或单次行程）已有非零原生值，优先保留原生值；
     * - 若主行缺失或对应字段为 0，则结合轨迹（主行自身 trajectory 或当日 fallbackTrips）估算并汇总。
     */
    fun summarize(rows: List<JsonObject>, fallbackTrips: List<JsonObject> = emptyList()): RideBehaviorSummary {
        // 单段行程直接走 analyzeTrip（含 trajectory 估算）
        if (fallbackTrips.isEmpty() && rows.size == 1 && rows.first().text("trajectory").isNotBlank()) {
            return analyzeTrip(rows.first())
        }

        val tripSummaries = fallbackTrips.map(::analyzeTrip)
        val rowSummaries = if (fallbackTrips.isEmpty()) {
            rows.map { row ->
                if (row.text("trajectory").isNotBlank()) analyzeTrip(row) else rawOnly(row)
            }
        } else {
            rows.map(::rawOnly)
        }

        fun mergeField(selector: (RideBehaviorSummary) -> RideBehaviorMetric?): RideBehaviorMetric? {
            val primary = sumMetrics(rowSummaries.map(selector))
            if (primary != null && primary.count > 0) return primary
            val fromTrips = sumMetrics(tripSummaries.map(selector))
            if (fromTrips != null && (fromTrips.count > 0 || primary == null)) return fromTrips
            return primary
        }

        return RideBehaviorSummary(
            accel = mergeField { it.accel },
            brake = mergeField { it.brake },
            bend = mergeField { it.bend },
        )
    }

    /** 根据字段名提取最终数值（供通用列表循环复用）。 */
    fun metricForField(summary: RideBehaviorSummary, field: String): RideBehaviorMetric? = when (field) {
        "accelerationTimes" -> summary.accel
        "brakesTimes" -> summary.brake
        "bendingTimes" -> summary.bend
        else -> null
    }

    private fun rawOnly(row: JsonObject): RideBehaviorSummary {
        fun metric(vararg keys: String): RideBehaviorMetric? =
            row.number(*keys)?.takeIf { it >= 0.0 }?.let { RideBehaviorMetric(it.roundToInt(), estimated = false) }
        return RideBehaviorSummary(
            accel = metric("accelerationTimes", "accelerationTimesDay"),
            brake = metric("brakesTimes", "brakesTimesDay", "brakeTimes"),
            bend = metric("bendingTimes", "bendingTimesDay", "bendTimes", "corneringTimes", "bendNum"),
        )
    }

    private fun resolveMetric(
        rawValue: Double?,
        samples: List<Sample>,
        estimator: (List<Sample>) -> Int,
    ): RideBehaviorMetric? {
        if (rawValue != null && rawValue > 0.0) {
            return RideBehaviorMetric(rawValue.roundToInt(), estimated = false)
        }
        if (samples.size >= 2) {
            val estimated = estimator(samples)
            if (estimated > 0) return RideBehaviorMetric(estimated, estimated = true)
            return RideBehaviorMetric(0, estimated = false)
        }
        return rawValue?.let { RideBehaviorMetric(it.roundToInt(), estimated = false) }
    }

    private fun sumMetrics(items: List<RideBehaviorMetric?>): RideBehaviorMetric? {
        val valid = items.filterNotNull()
        if (valid.isEmpty()) return null
        val total = valid.sumOf { it.count }
        val estimated = total > 0 && valid.any { it.estimated && it.count > 0 }
        return RideBehaviorMetric(total, estimated = estimated)
    }

    private fun extractSamples(trajectory: String): List<Sample> {
        if (trajectory.isBlank()) return emptyList()
        var fallbackIndex = 0
        return buildList {
            trajectory.splitToSequence('&').take(20_000).forEach { raw ->
                val fields = raw.split(',')
                val lon = fields.getOrNull(0)?.trim()?.toDoubleOrNull()?.takeIf { it.isFinite() && it in -180.0..180.0 }
                val lat = fields.getOrNull(1)?.trim()?.toDoubleOrNull()?.takeIf { it.isFinite() && it in -85.0..85.0 }
                if (lon == null || lat == null || (abs(lat) < 1e-4 && abs(lon) < 1e-4)) return@forEach
                val speed = fields.getOrNull(2)?.trim()?.toDoubleOrNull()?.takeIf { it.isFinite() && it in 0.0..250.0 } ?: 0.0
                val rawTime = fields.getOrNull(3)?.trim()
                val timeMs = androidRideMillis(rawTime) ?: rawTime?.let(::androidRideWallTime)
                val timeSec = if (timeMs != null) timeMs / 1000.0 else (fallbackIndex++ * 3.0)
                add(Sample(latitude = lat, longitude = lon, speedKmh = speed, timeSec = timeSec))
            }
        }
            .distinctBy { it.timeSec }
            .sortedBy { it.timeSec }
    }

    // --- 急加速估算（与急刹对称的速度差分物理模型，10 秒内合并） ---

    internal fun countAccelerations(trajectory: String): Int = countAccelerations(extractSamples(trajectory))

    private fun countAccelerations(samples: List<Sample>): Int {
        if (samples.size < 2) return 0
        val hits = mutableListOf<AccelHit>()
        for (i in 0 until samples.size - 1) {
            val dt = samples[i + 1].timeSec - samples[i].timeSec
            if (dt <= 0.0 || dt > GAP_MAX_SECONDS) continue
            if (samples[i + 1].speedKmh < SPEED_MIN_KMH) continue

            val accel = (samples[i + 1].speedKmh - samples[i].speedKmh) / 3.6 / dt
            if (accel < ACCEL_MIN_MS2 || accel > ACCEL_MAX_MS2) continue

            val time = samples[i + 1].timeSec
            val last = hits.lastOrNull()
            if (last != null && time - last.timeSec <= EVENT_MERGE_SECONDS) {
                if (accel > last.magnitude) {
                    hits[hits.lastIndex] = AccelHit(timeSec = time, magnitude = accel)
                }
            } else {
                hits += AccelHit(timeSec = time, magnitude = accel)
            }
        }
        return hits.size
    }

    // --- 急刹车估算（对齐 RideAnalysis / ZeehoRideFill） ---

    internal fun countBrakes(trajectory: String): Int = countBrakes(extractSamples(trajectory))

    private fun countBrakes(samples: List<Sample>): Int {
        if (samples.size < 2) return 0
        val hits = mutableListOf<AccelHit>()
        for (i in 0 until samples.size - 1) {
            val dt = samples[i + 1].timeSec - samples[i].timeSec
            if (dt <= 0.0 || dt > GAP_MAX_SECONDS) continue
            if (samples[i].speedKmh < SPEED_MIN_KMH) continue

            val accel = (samples[i + 1].speedKmh - samples[i].speedKmh) / 3.6 / dt
            if (accel > -ACCEL_MIN_MS2 || accel < -ACCEL_MAX_MS2) continue

            val time = samples[i + 1].timeSec
            val mag = -accel
            val last = hits.lastOrNull()
            if (last != null && time - last.timeSec <= EVENT_MERGE_SECONDS) {
                // 同一脚刹车只保留减速度最剧烈的那一段
                if (mag > last.magnitude) {
                    hits[hits.lastIndex] = AccelHit(timeSec = time, magnitude = mag)
                }
            } else {
                hits += AccelHit(timeSec = time, magnitude = mag)
            }
        }
        return hits.size
    }

    // --- 压弯估算（航向角三点圆均值平滑 + 同向累计转角，对齐 RideAnalysis / ZeehoRideFill） ---

    internal fun countBends(trajectory: String): Int = countBends(extractSamples(trajectory))

    private fun countBends(samples: List<Sample>): Int {
        val count = samples.size
        if (count < 4) return 0

        // 整趟不足 3 km 不参与压弯统计，避免小区内挪车或掉头被误判
        var routeMeters = 0.0
        for (i in 0 until count - 1) {
            routeMeters += distanceMeters(samples[i], samples[i + 1])
        }
        if (routeMeters < BEND_MIN_METERS) return 0

        // 1) 计算每段航向角；距离过短或时间断档标记为 NaN
        val headings = DoubleArray(count - 1) { Double.NaN }
        for (i in 0 until count - 1) {
            val distance = distanceMeters(samples[i], samples[i + 1])
            val dt = samples[i + 1].timeSec - samples[i].timeSec
            if (distance < BEND_SEGMENT_DIST_MIN_M || dt <= 0.0 || dt > GAP_MAX_SECONDS) continue
            headings[i] = bearingDegrees(samples[i], samples[i + 1])
        }

        // 2) 三点圆均值平滑，压掉 GPS 抖动锯齿
        val smoothed = DoubleArray(count - 1) { Double.NaN }
        for (i in 0 until count - 1) {
            val current = headings[i]
            if (current.isNaN()) continue
            val previous = if (i > 0 && !headings[i - 1].isNaN()) headings[i - 1] else null
            val next = if (i < count - 2 && !headings[i + 1].isNaN()) headings[i + 1] else null
            smoothed[i] = when {
                previous != null && next != null -> midAngle(midAngle(previous, current), next)
                previous != null -> midAngle(previous, current)
                next != null -> midAngle(current, next)
                else -> current
            }
        }

        // 3) 逐点判定是否处于有效转弯中
        val turning = BooleanArray(count)
        val deltaHeading = DoubleArray(count)
        val direction = IntArray(count)
        for (i in 1 until count - 1) {
            if (smoothed[i - 1].isNaN() || smoothed[i].isNaN()) continue
            val delta = angleDifference(smoothed[i - 1], smoothed[i])
            deltaHeading[i] = delta

            val speed = max(samples[i - 1].speedKmh, samples[i].speedKmh)
            if (speed < BEND_SPEED_MIN_KMH || speed > BEND_SPEED_MAX_KMH) continue
            if (abs(delta) >= BEND_STEP_MAX_DEGREES || abs(delta) < BEND_SEED_DEGREES) continue

            turning[i] = true
            direction[i] = if (delta > 0.0) 1 else -1
        }

        // 4) 合并连续同向的转角段
        val runs = mutableListOf<BendRun>()
        var current: BendRun? = null
        for (i in 1 until count - 1) {
            if (turning[i]) {
                val active = current
                if (active == null) {
                    current = BendRun(start = i, end = i, cumulative = abs(deltaHeading[i]), sign = direction[i])
                } else if (active.sign == direction[i]) {
                    active.end = i
                    active.cumulative += abs(deltaHeading[i])
                } else {
                    runs += active
                    current = BendRun(start = i, end = i, cumulative = abs(deltaHeading[i]), sign = direction[i])
                }
            } else if (current != null) {
                runs += current
                current = null
            }
        }
        current?.let { runs += it }

        // 5) 按累计转角区间、速度与冷却时间过滤并计数
        var bendCount = 0
        var lastBendTime = -1e9
        var lastSign = 0
        for (run in runs) {
            if (run.cumulative < BEND_CUM_MIN_DEGREES || run.cumulative > BEND_CUM_CAP_DEGREES) continue
            var maxSpeed = 0.0
            for (idx in run.start..run.end) {
                maxSpeed = max(maxSpeed, samples[idx].speedKmh)
            }
            if (maxSpeed < BEND_SPEED_MIN_KMH || maxSpeed > BEND_SPEED_MAX_KMH) continue
            val bendTime = samples[run.end].timeSec
            if (run.sign == lastSign && bendTime - lastBendTime < BEND_MERGE_SECONDS) {
                lastBendTime = bendTime
                continue
            }
            bendCount += 1
            lastBendTime = bendTime
            lastSign = run.sign
        }
        return bendCount
    }

    // --- 球面几何辅助 ---

    private fun distanceMeters(from: Sample, to: Sample): Double {
        val lat1 = from.latitude * PI / 180.0
        val lat2 = to.latitude * PI / 180.0
        val dLat = (to.latitude - from.latitude) * PI / 180.0
        val dLon = (to.longitude - from.longitude) * PI / 180.0
        val sinLat = sin(dLat / 2.0)
        val sinLon = sin(dLon / 2.0)
        val a = sinLat * sinLat + cos(lat1) * cos(lat2) * sinLon * sinLon
        val c = 2.0 * atan2(sqrt(a), sqrt((1.0 - a).coerceAtLeast(0.0)))
        return EARTH_RADIUS_M * c
    }

    private fun bearingDegrees(from: Sample, to: Sample): Double {
        val lat1 = from.latitude * PI / 180.0
        val lat2 = to.latitude * PI / 180.0
        val dLon = (to.longitude - from.longitude) * PI / 180.0
        val y = sin(dLon) * cos(lat2)
        val x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return atan2(y, x) * 180.0 / PI
    }

    private fun angleDifference(from: Double, to: Double): Double {
        var value = to - from
        while (value > 180.0) value -= 360.0
        while (value < -180.0) value += 360.0
        return value
    }

    private fun midAngle(from: Double, to: Double): Double = from + angleDifference(from, to) / 2.0
}
