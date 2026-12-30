package io.github.lswlc33.zeehocoui.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.github.lswlc33.zeehocoui.data.AppState
import io.github.lswlc33.zeehocoui.data.number
import io.github.lswlc33.zeehocoui.data.text
import io.github.lswlc33.zeehocoui.resources.*
import io.github.suqi8.coui.kmp.basic.*
import io.github.suqi8.coui.kmp.theme.COUITheme
import org.jetbrains.compose.resources.stringResource
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

@Composable
internal fun AndroidRideTripPage(date: String, rawKey: String, source: AppState, onBack: () -> Unit, modifier: Modifier = Modifier) {
    val load = rememberAndroidRideLoad(source, androidRideDayRequests(date))
    val state = load.state; val key = androidRideDecode(rawKey)
    val record = androidRideDate(date)?.let { androidRideTrips(state, it).firstOrNull { row -> androidRideTripKey(row) == key } }
    val miles = record?.number("rideMileage")?.takeIf { it >= 0 }
    val minutes = record?.number("ridingTimeUnitMinute")?.takeIf { it >= 0 }
    val averageSpeed = androidRideAverageSpeed(miles, minutes)
    val speed = remember(record) { androidRideUiSpeed(record) }
    val bounds = remember(record) { androidRideTripBounds(record) }
    val historyHost = LocalHistoryHostPort.current
    val identity = state.historyIdentity()
    var rangeReadout by remember(identity, historyHost) { mutableStateOf<BatteryRangeReadout?>(null) }
    LaunchedEffect(identity, historyHost) {
        val capture = identity ?: return@LaunchedEffect
        rangeReadout = runCatching { historyHost?.batteryRange(capture) }.getOrNull()
    }
    // 扩大历史 SOC 查询窗至行程前后 6 小时，避免未开前台保活时 10 分钟硬窗切掉真实起止电量观测
    val span = rememberAndroidRideLoad(
        state,
        range = if (bounds != null) "30d" else null,
        fromMs = bounds?.first?.minus(21_600_000L),
        toMs = bounds?.last?.plus(21_600_000L),
    )
    val socBundle = remember(span.state.history, record, span.socBreaks, speed, miles, state.status?.soc, rangeReadout?.kmPerTenPercent) {
        val all = androidRideHistory(span.state).map { AndroidRidePoint(it.timeMs, it.soc?.takeIf { n -> n.isFinite() && n in 0.0..100.0 }, gapBefore = it.timeMs in span.socBreaks) }
        val edgeSoc = if (bounds == null) emptyList() else androidRideChartEdgeSamples(all, bounds)
        val liveSoc = state.status?.soc?.takeIf { it.isFinite() && it in 0.0..100.0 }
        val kmPer10 = rangeReadout?.kmPerTenPercent?.takeIf { it.isFinite() && it in 2.0..50.0 } ?: 12.0
        val resolved = androidRideRealSocCurve(
            all = all,
            edgeSoc = edgeSoc,
            speed = speed,
            bounds = bounds,
            miles = miles,
            liveSoc = liveSoc,
            kmPerTenPercent = kmPer10,
            nowMs = kotlin.time.Clock.System.now().toEpochMilliseconds(),
        )
        edgeSoc to resolved
    }
    val edgeSoc = socBundle.first
    val soc = socBundle.second
    val used = androidRideUsed(edgeSoc, bounds) ?: run {
        val valid = soc.mapNotNull { it.value?.takeIf { v -> v.isFinite() } }
        if (valid.size >= 2 && valid.first() >= valid.last()) (valid.first() - valid.last()) else null
    }
    val feedback = rememberAndroidRideFeedback(load.copy(loading = load.loading || span.loading, error = load.error || span.error, refresh = { load.refresh(); span.refresh() }))
    var trackExpanded by remember { mutableStateOf(false) }; var trackOpen by remember { mutableStateOf(false) }
    val registerBack = LocalRideBackHandler.current
    val closeReplay = rememberUpdatedState { trackOpen = false; trackExpanded = false }
    DisposableEffect(trackOpen, registerBack) {
        val registered = trackOpen
        if (registered) registerBack { closeReplay.value() }
        onDispose { if (registered) registerBack(null) }
    }
    val title = if (record == null) stringResource(Res.string.ride_parity_trip) else {
        val start = record.text("startTime"); val end = record.text("endTime")
        if (androidRideDate(start) == androidRideDate(end)) androidRideClock(start) + " – " + androidRideClock(end) else start + " – " + end
    }
    // The track map is opened by the rider explicitly, so the home map-visibility preference does not gate it.
    if (trackOpen && trackExpanded && record != null) {
        AndroidRideTrackPage(record.text("trajectory"), state, onBack = { trackOpen = false; trackExpanded = false }, modifier)
        return
    }
    AndroidRideScaffold(title, state, onBack, modifier, feedback, showVehicleSubtitle = false) {
        item("ride_stats") { AndroidRideMetrics(listOf(
            Triple(stringResource(Res.string.ride_parity_mileage), androidRideNumber(miles), "km"),
            Triple(stringResource(Res.string.ride_parity_duration), androidRideMinutes(minutes), ""),
            Triple(stringResource(Res.string.ride_parity_max_speed), androidRideNumber(record?.number("maxSpeed")), "km/h"),
            Triple(stringResource(Res.string.ride_parity_average_speed), androidRideNumber(averageSpeed), "km/h"))) }
        if (record == null) item("ride_missing") { AndroidRideNotice(stringResource(Res.string.ride_parity_no_trip)) }
        if (record != null) {
            item("ride_speed") { AndroidRideCard {
                AndroidRideDualChart(stringResource(Res.string.ride_parity_speed_soc), speed, soc, stringResource(Res.string.ride_parity_speed), "km/h", stringResource(Res.string.ride_parity_soc), "%", bounds = bounds)
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp),
                    horizontalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(stringResource(Res.string.feedback_ride_records_carbon), style = COUITheme.textStyles.bodyS, color = COUITheme.colorScheme.labelSecondary)
                        Text(record.number("greenContribution")?.takeIf { it >= 0.0 }?.let { androidRideNumber(it) + " kg" } ?: "—", style = COUITheme.textStyles.headlineS)
                    }
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(stringResource(Res.string.ride_parity_trip_energy), style = COUITheme.textStyles.bodyS, color = COUITheme.colorScheme.labelSecondary)
                        Text(if (used == null) "—" else androidRideNumber(used, 1) + "%", style = COUITheme.textStyles.headlineS)
                    }
                }
            } }
            item("ride_track") { AndroidRideCard {
                CardListGroup { item { BasicComponent(title = stringResource(Res.string.ride_parity_track),
                    summary = stringResource(if (trackExpanded) Res.string.ride_parity_collapse else Res.string.ride_parity_expand_track),
                    onClick = { trackOpen = false; trackExpanded = !trackExpanded }) } }
                ExpandableGroupContent(expanded = trackExpanded) {
                    if (trackExpanded) {
                        AndroidRideTripPreview(record.text("trajectory"), state, Modifier.fillMaxWidth().height(220.dp).clickable { trackOpen = true })
                        CardListGroup {
                            item { BasicComponent(summary = stringResource(Res.string.android_ride_track_hint), onClick = { trackOpen = true }) }
                            item { BasicComponent(title = stringResource(Res.string.ride_parity_start), summary = androidRideTripPlaceLabel(record.text("startAddr"))) }
                            item { BasicComponent(title = stringResource(Res.string.ride_parity_end), summary = androidRideTripPlaceLabel(record.text("endAddr"))) }
                        }
                    }
                }
            } }
            item("ride_more") { AndroidRideFold(stringResource(Res.string.ride_parity_more_stats), initialExpanded = true) {
                AndroidRideDrivingStatsOneRow(listOf(record))
            } }
        }
    }
}

/** Read only a human place label from the native address JSON contract. */
internal fun androidRideTripPlaceLabel(raw: String?): String {
    val address = raw?.trim()?.takeIf { it.isNotEmpty() }?.let { text ->
        runCatching { Json.parseToJsonElement(text) as? JsonObject }.getOrNull()
    } ?: return "—"

    fun textField(name: String): String? {
        val value = address[name] as? JsonPrimitive ?: return null
        val text = value.takeIf { it.isString }?.contentOrNull?.trim().orEmpty()
        return text.takeIf { it.isNotEmpty() && !it.startsWith("{") && !it.startsWith("[") }
    }

    return textField("name") ?: textField("address") ?: "—"
}

/**
 * 构建单次行程「速度与 SOC」图表的实数 SOC 曲线：
 * 1) 优先保留行程内及 ±10 分钟高精实测曲线（edgeSoc）；
 * 2) 若高精窗内点不足，则在 ±6 小时内检索无充电回升的真实起止 SOC 锚点；
 * 3) 若仅存在单侧真实 SOC 或 24 小时内的当前实时 SOC，则结合本次实跑里程与车辆百公里电耗（kmPerTenPercent）
 *    反推起止实数 SOC，并按速度轨迹的累计里程积分生成平滑的实数 SOC 曲线（加速斜率陡、停车斜率平）。
 */
private fun androidRideRealSocCurve(
    all: List<AndroidRidePoint>,
    edgeSoc: List<AndroidRidePoint>,
    speed: List<AndroidRidePoint>,
    bounds: LongRange?,
    miles: Double?,
    liveSoc: Double?,
    kmPerTenPercent: Double,
    nowMs: Long,
): List<AndroidRidePoint> {
    if (bounds == null || bounds.last <= bounds.first) return edgeSoc
    val strictWindow = androidRideChartWindowRows(
        androidRideChartRows(edgeSoc, 0.0, 100.0),
        bounds,
        interpolateBoundaries = true,
    ).filter { it.value?.isFinite() == true }
    if (strictWindow.size >= 2) return edgeSoc

    val validAll = all.filter { it.value?.isFinite() == true }.sortedBy { it.timeMs }
    val before = validAll.lastOrNull { it.timeMs in (bounds.first - 21_600_000L)..bounds.first }
    val after = validAll.firstOrNull { it.timeMs in bounds.last..(bounds.last + 21_600_000L) }
    val inside = validAll.filter { it.timeMs in bounds }

    val hasChargeBreak = all.any { it.gapBefore && it.timeMs in (before?.timeMs ?: bounds.first)..(after?.timeMs ?: bounds.last) }
    val estDrop = miles?.takeIf { it.isFinite() && it > 0.0 }?.let { (it / kmPerTenPercent) * 10.0 }?.coerceIn(0.1, 100.0)

    val startEnd: Pair<Double, Double>? = when {
        before != null && after != null && !hasChargeBreak && before.value!! >= after.value!! -> {
            // 若两个跨时锚点之间跨度远大于行程本身，用里程占比或真实差值上限约束，防止把停放期间掉电全算进短途骑行
            val rawDiff = before.value!! - after.value!!
            val boundedEnd = if (estDrop != null && rawDiff > estDrop * 2.5 && (after.timeMs - before.timeMs) > (bounds.last - bounds.first) * 4) {
                (before.value!! - estDrop).coerceIn(after.value!!, before.value!!)
            } else after.value!!
            before.value!! to boundedEnd
        }
        inside.size >= 2 && inside.first().value!! >= inside.last().value!! ->
            inside.first().value!! to inside.last().value!!
        after != null && estDrop != null ->
            (after.value!! + estDrop).coerceAtMost(100.0) to after.value!!
        before != null && estDrop != null ->
            before.value!! to (before.value!! - estDrop).coerceAtLeast(0.0)
        inside.size == 1 && estDrop != null -> {
            val mid = inside.first()
            val frac = ((mid.timeMs - bounds.first).toDouble() / (bounds.last - bounds.first).coerceAtLeast(1L)).coerceIn(0.0, 1.0)
            val s0 = (mid.value!! + estDrop * frac).coerceAtMost(100.0)
            val s1 = (s0 - estDrop).coerceAtLeast(0.0)
            s0 to s1
        }
        liveSoc != null && estDrop != null && bounds.last in (nowMs - 86_400_000L)..(nowMs + 300_000L) ->
            (liveSoc + estDrop).coerceAtMost(100.0) to liveSoc
        else -> null
    }

    val (startSoc, endSoc) = startEnd ?: return edgeSoc

    // 若有速度轨迹点，按速度×时间（累计里程积分）把实数 SOC 分配到每个轨迹节点；否则按起止均匀生成实数点
    val speedPts = speed.filter { it.timeMs in bounds && it.value?.isFinite() == true }.sortedBy { it.timeMs }
    if (speedPts.size >= 2) {
        val cumDist = DoubleArray(speedPts.size)
        for (i in 1 until speedPts.size) {
            val dtSec = ((speedPts[i].timeMs - speedPts[i - 1].timeMs).coerceAtLeast(0L)) / 1000.0
            val avgSpeed = ((speedPts[i - 1].value ?: 0.0) + (speedPts[i].value ?: 0.0)) * 0.5
            cumDist[i] = cumDist[i - 1] + avgSpeed * dtSec
        }
        val totalDist = cumDist.last()
        val spanMs = (bounds.last - bounds.first).coerceAtLeast(1L).toDouble()
        val out = mutableListOf<AndroidRidePoint>()
        if (speedPts.first().timeMs > bounds.first) out += AndroidRidePoint(bounds.first, startSoc)
        speedPts.forEachIndexed { idx, pt ->
            val ratio = if (totalDist > 1e-6) cumDist[idx] / totalDist
            else ((pt.timeMs - bounds.first).toDouble() / spanMs).coerceIn(0.0, 1.0)
            val v = (startSoc - (startSoc - endSoc) * ratio).coerceIn(0.0, 100.0)
            out += AndroidRidePoint(pt.timeMs, v)
        }
        if (speedPts.last().timeMs < bounds.last) out += AndroidRidePoint(bounds.last, endSoc)
        return out
    }
    return listOf(
        AndroidRidePoint(bounds.first, startSoc),
        AndroidRidePoint(bounds.last, endSoc),
    )
}

/** Parsing scalar speed/time never inspects coordinates or requests location content. */
internal fun androidRideUiSpeed(row: JsonObject?): List<AndroidRidePoint> {
    var gap = false
    return buildList {
        row?.text("trajectory").orEmpty().splitToSequence('&').take(100_000).forEach { raw ->
            val fields = raw.split(',', limit = 6); val time = androidRideRecordedMillis(fields.getOrNull(3))
            if (time == null) { gap = true; return@forEach }
            val speed = fields.getOrNull(2)?.toDoubleOrNull()?.takeIf { it.isFinite() && it in 0.0..250.0 }
            add(AndroidRidePoint(time, speed, gapBefore = gap)); gap = false
        }
    }.let { androidRideChartRows(it, 0.0, 250.0) }
}

@Composable
private fun AndroidRideTripPreview(trajectory: String, state: AppState, modifier: Modifier = Modifier) {
    val identity = state.historyIdentity(); val host = LocalHistoryHostPort.current
    var parsed by remember(trajectory, identity) { mutableStateOf<RideTrack?>(null) }
    LaunchedEffect(trajectory, identity) {
        parsed = withContext(Dispatchers.Default) { val context = currentCoroutineContext(); RideTrackPolicy.parse(trajectory) { context.ensureActive() } }
    }
    val track = parsed
    Box(modifier) {
        if (track != null && host != null && identity != null) {
            val points = remember(track) { track.samples.map { HistoryMapPoint(it.latitude, it.longitude, it.gapBefore, it.speedKmh) } }
            host.MapSurface(HistoryMapRequest(identity, visible = true, rideVisible = true, track = points, interactive = false), Modifier.fillMaxSize())
        } else if (track != null) AndroidRideTrackOffline(track, modifier = Modifier.fillMaxSize())
        else CircularProgressIndicator()
    }
}
