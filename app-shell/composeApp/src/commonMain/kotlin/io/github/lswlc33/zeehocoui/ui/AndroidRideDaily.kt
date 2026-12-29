package io.github.lswlc33.zeehocoui.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.background
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.github.lswlc33.zeehocoui.data.AppState
import io.github.lswlc33.zeehocoui.data.number
import io.github.lswlc33.zeehocoui.data.text
import io.github.lswlc33.zeehocoui.resources.*
import io.github.suqi8.coui.kmp.basic.*
import io.github.suqi8.coui.kmp.icon.COUIIcons
import io.github.suqi8.coui.kmp.icon.extended.ChevronForward
import io.github.suqi8.coui.kmp.icon.extended.Months
import io.github.suqi8.coui.kmp.preference.ArrowPreference
import io.github.suqi8.coui.kmp.theme.COUITheme
import org.jetbrains.compose.resources.stringResource
import kotlin.math.round

@Composable
internal fun AndroidRideDayPage(
    rawDate: String,
    source: AppState,
    onBack: (() -> Unit)?,
    onOpen: (String) -> Unit,
    modifier: Modifier = Modifier,
    loadActive: Boolean = true,
    embeddedInTab: Boolean = false,
    overlays: @Composable () -> Unit = {},
) {
    val date = androidRideDate(rawDate)
    val load = rememberAndroidRideLoad(source, androidRideDayRequests(rawDate), active = loadActive)
    val state = load.state; val days = androidRideDays(state); val day = days.firstOrNull { it.date == date }
    val trips = if (date == null) emptyList() else androidRideTrips(state, date)
    val bounds = trips.mapNotNull(::androidRideTripBounds)
    val from = bounds.minOfOrNull { it.first }?.minus(600_000L); val to = bounds.maxOfOrNull { it.last }?.plus(600_000L)
    val local = rememberAndroidRideLoad(state, range = if (from != null && to != null) "30d" else null, fromMs = from, toMs = to, active = loadActive)
    val points = androidRideHistory(local.state).map { AndroidRidePoint(it.timeMs, it.soc, gapBefore = it.timeMs in local.socBreaks) }
    val monthMiles = date?.let { androidRideMonthMetric(state, it.take(7), "rideMileage", days) }
    val share = if (day?.mileage != null && monthMiles != null && monthMiles > 0) round(day.mileage!! / monthMiles * 100) else null
    val feedback = rememberAndroidRideFeedback(load.copy(loading = load.loading || local.loading, error = load.error || local.error,
        refresh = { load.refresh(); local.refresh() }))
    val today = androidRideToday(source)
    val title = when {
        date == today -> stringResource(Res.string.ride_parity_today)
        date == androidRideShiftDay(today, -1) -> stringResource(Res.string.ride_parity_yesterday)
        date == null -> stringResource(Res.string.ride_parity_day)
        else -> date.substring(5).replace('-', '.') + " " + androidRideWeekdayLabel(date)
    }
    AndroidRideScaffold(
        title = title,
        state = state,
        onBack = onBack,
        modifier = modifier,
        feedback = feedback,
        overlays = overlays,
        showVehicleSubtitle = false,
        useMaterialActionButtons = embeddedInTab,
        extraActions = {
            if (embeddedInTab) {
                IconButton(onClick = { onOpen("ride") }, material = true) {
                    Icon(COUIIcons.Months, stringResource(Res.string.ride_parity_history))
                }
            }
        },
    ) {
        item("ride_day_primary") {
            val metrics = listOf(
                Triple(stringResource(Res.string.ride_parity_mileage), androidRideNumber(day?.mileage), "km"),
                Triple(stringResource(Res.string.ride_parity_duration), androidRideMinutes(day?.minutes), ""),
                Triple(stringResource(Res.string.ride_parity_max_speed), androidRideNumber(day?.maxSpeed), "km/h"),
                Triple(stringResource(Res.string.ride_parity_segments), if (trips.isNotEmpty()) trips.size.toString() else if (day?.mileage == 0.0) "0" else "—", ""),
                Triple(stringResource(Res.string.ride_parity_month_share), androidRideNumber(share, 0), "%"),
                Triple(stringResource(Res.string.feedback_ride_records_carbon), androidRideNumber(androidRideCarbon(trips)), stringResource(Res.string.android_ride_kg)),
            )
            AndroidRideCard { Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                metrics.chunked(3).forEach { row -> Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                    row.forEach { (label, value, unit) -> AndroidRideMetricValue(label, value, unit, Modifier.weight(1f)) }
                } }
            } }
        }
        item("ride_day_trips") {
            AndroidRideSection(stringResource(Res.string.ride_parity_trips))
            AndroidRideCard { CardListGroup {
                if (trips.isEmpty()) item { BasicComponent(summary = stringResource(if (day?.mileage == 0.0) Res.string.ride_parity_no_rides else Res.string.ride_parity_no_trips)) }
                trips.forEach { trip -> item {
                    val energy = androidRideUsed(points, androidRideTripBounds(trip))
                    val duration = androidRideMinutes(trip.number("ridingTimeUnitMinute"))
                    val maximum = androidRideNumber(trip.number("maxSpeed"))
                    BasicComponent(title = androidRideClock(trip.text("startTime")) + " – " + androidRideClock(trip.text("endTime")),
                        summary = if (energy == null) stringResource(Res.string.feedback_ride_records_trip_meta, duration, maximum)
                            else stringResource(Res.string.feedback_ride_records_trip_meta_battery, duration, maximum, androidRideNumber(energy, 0) + "%"),
                        onClick = { onOpen("ride_trip/" + date + "/" + androidRideEncode(androidRideTripKey(trip))) }, endActions = {
                            Text(androidRideNumber(trip.number("rideMileage")), style = COUITheme.textStyles.headlineXS)
                            Text(" km", style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelSecondary)
                            Icon(COUIIcons.ChevronForward, null, Modifier.size(16.dp))
                        })
                } }
            } }
        }
        item("ride_day_hours") { AndroidRideFold(stringResource(Res.string.ride_parity_hour_split)) {
            if (trips.isEmpty()) BasicComponent(summary = stringResource(Res.string.ride_parity_no_samples))
            else AndroidRideHourGrid(androidRideHourBuckets(trips))
        } }
        item("ride_day_more") {
            AndroidRideFold(stringResource(Res.string.ride_parity_more_stats), initialExpanded = true) {
                AndroidRideDrivingStatsOneRow(listOfNotNull(day?.row), fallbackTrips = trips)
            }
        }
        if (embeddedInTab) {
            item("ride_day_history") {
                AndroidRideCard {
                    CardListGroup {
                        item {
                            ArrowPreference(
                                title = stringResource(Res.string.ride_parity_history),
                                summary = stringResource(Res.string.ios_ride_all_history_hint),
                                startAction = {
                                    Icon(
                                        COUIIcons.Months,
                                        null,
                                        Modifier.size(24.dp),
                                        tint = COUITheme.colorScheme.primary,
                                    )
                                },
                                onClick = { onOpen("ride") },
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun AndroidRideDrivingStatsOneRow(
    rows: List<kotlinx.serialization.json.JsonObject>,
    fallbackTrips: List<kotlinx.serialization.json.JsonObject> = emptyList(),
) {
    val fields = listOf(
        Res.string.ride_parity_acceleration to "accelerationTimes",
        Res.string.ride_parity_brakes to "brakesTimes",
        Res.string.feedback_ride_records_cornering to "bendingTimes",
    )
    // 服务端原生值优先；AE3 Pro 等服务端上报 0 或缺失时自动使用轨迹物理估算补齐
    val summary = remember(rows, fallbackTrips) {
        AndroidRideBehaviorAnalysis.summarize(rows, fallbackTrips)
    }
    Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            fields.forEach { (label, field) ->
                val metric = AndroidRideBehaviorAnalysis.metricForField(summary, field)
                AndroidRideMetricValue(
                    stringResource(label),
                    androidRideNumber(metric?.count?.toDouble(), 0),
                    stringResource(Res.string.android_ride_times),
                    Modifier.weight(1f),
                )
            }
        }
        if (summary.hasAnyEstimated) {
            Text(
                stringResource(Res.string.ios_ride_behavior_estimated_hint),
                style = COUITheme.textStyles.bodyXS,
                color = COUITheme.colorScheme.labelTertiary,
            )
        }
    }
}

@Composable
private fun AndroidRideHourGrid(values: List<Double>) {
    Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        values.chunked(6).forEachIndexed { row, hours -> Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            hours.forEachIndexed { column, km ->
                val color = when {
                    km <= 0.0 -> COUITheme.colorScheme.container8
                    km <= 8.0 -> COUITheme.colorScheme.primary.copy(alpha = 0.30f)
                    km <= 20.0 -> COUITheme.colorScheme.primary.copy(alpha = 0.52f)
                    km <= 35.0 -> COUITheme.colorScheme.primary.copy(alpha = 0.76f)
                    else -> COUITheme.colorScheme.primary
                }
                Column(Modifier.weight(1f).clip(RoundedCornerShape(8.dp)).background(color).padding(vertical = 6.dp),
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    Text((row * 6 + column).toString().padStart(2, '0'), style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelSecondary)
                    Text(if (km > 0) androidRideNumber(km) else "—", style = COUITheme.textStyles.bodyXS, maxLines = 1)
                }
            }
            repeat(6 - hours.size) { Spacer(Modifier.weight(1f)) }
        } }
        Text(stringResource(Res.string.android_ride_hour_used), style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelTertiary)
    }
}
