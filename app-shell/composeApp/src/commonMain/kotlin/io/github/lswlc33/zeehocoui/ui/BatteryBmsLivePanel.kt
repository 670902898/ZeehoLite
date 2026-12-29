package io.github.lswlc33.zeehocoui.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.lswlc33.zeehocoui.platform.DeviceExternalSnapshot
import io.github.suqi8.coui.kmp.basic.*
import io.github.suqi8.coui.kmp.theme.COUITheme
import kotlinx.coroutines.delay
import kotlin.math.abs
import kotlin.math.round
import kotlin.time.Clock

/**
 * 蓝牙电池（蚂蚁保护板等外接 BMS）真实数据详情面板：
 * 供「电池详情页（已连蓝牙电池时优先展示）」与「外接 BMS 详情页」共用，
 * 完整呈现总压、真实 SOC、电量进度条、剩余/总容量、电流/功率/压差、MOS 与均衡状态、
 * 循环次数、健康度、MOS/均衡/T1..Tn 全探头温度、以及全串单体电芯电压网格。
 */
@Composable
internal fun BatteryBmsLivePanel(
    snapshot: DeviceExternalSnapshot,
    modifier: Modifier = Modifier,
    onManage: (() -> Unit)? = null,
) {
    val device = snapshot.telemetryDevice ?: snapshot.remembered ?: return
    val accentGreen = Color(0xFF34C759)
    val accentOrange = Color(0xFFFF9F0A)
    val accentBlue = Color(0xFF0A84FF)
    var nowMs by remember { mutableStateOf(Clock.System.now().toEpochMilliseconds()) }
    LaunchedEffect(snapshot.lastDataAtMs) {
        while (true) {
            nowMs = Clock.System.now().toEpochMilliseconds()
            delay(1_000L)
        }
    }
    val ageSec = if (snapshot.lastDataAtMs > 0L) ((nowMs - snapshot.lastDataAtMs) / 1000L).coerceAtLeast(0L) else null
    val stateLabel = when (snapshot.chargeState) {
        "CHARGING" -> "充电中"
        "DISCHARGING" -> "放电中"
        "IDLE" -> "静止"
        else -> if (snapshot.connected) "实时" else "未连接"
    }
    val stateColor = when (snapshot.chargeState) {
        "CHARGING" -> accentGreen
        "DISCHARGING" -> accentOrange
        else -> COUITheme.colorScheme.labelSecondary
    }
    val specHeader = buildList {
        add(device.name.ifBlank { "蓝牙保护板" })
        snapshot.cellCount?.takeIf { it > 0 }?.let { add("${it}S") }
        if (snapshot.chemistry.isNotBlank()) add(snapshot.chemistry)
    }.joinToString(" · ")

    Column(modifier.fillMaxWidth()) {
        // 1. 顶部总览主卡：总电压 + SOC + 进度条 + 剩余/总容量 + 收发帧
        Card(
            Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp)
                .padding(bottom = 12.dp)
                .then(if (onManage != null) Modifier.clickable(onClick = onManage) else Modifier),
        ) {
            Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        specHeader,
                        style = COUITheme.textStyles.bodyS,
                        color = COUITheme.colorScheme.labelSecondary,
                        modifier = Modifier.weight(1f),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Row(
                        Modifier
                            .clip(CircleShape)
                            .background(COUITheme.colorScheme.container8)
                            .padding(horizontal = 10.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        Box(Modifier.size(6.dp).clip(CircleShape).background(if (snapshot.stale) COUITheme.colorScheme.labelTertiary else stateColor))
                        Text(stateLabel, style = COUITheme.textStyles.bodyXS, color = stateColor)
                    }
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom) {
                    Row(Modifier.weight(1f), verticalAlignment = Alignment.Bottom) {
                        Text(
                            bmsFmt(snapshot.voltage, 2),
                            style = COUITheme.textStyles.displayM,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 1,
                        )
                        Text(
                            " V",
                            style = COUITheme.textStyles.bodyM,
                            color = COUITheme.colorScheme.labelSecondary,
                            modifier = Modifier.padding(bottom = 5.dp),
                        )
                    }
                    snapshot.soc?.let { socVal ->
                        Row(verticalAlignment = Alignment.Bottom) {
                            Text(
                                socVal.toString(),
                                style = COUITheme.textStyles.headlineL,
                                color = if (socVal <= 15) accentOrange else accentGreen,
                                fontWeight = FontWeight.Bold,
                            )
                            Text(
                                " %",
                                style = COUITheme.textStyles.bodyS,
                                color = COUITheme.colorScheme.labelSecondary,
                                modifier = Modifier.padding(bottom = 3.dp),
                            )
                        }
                    }
                }
                snapshot.soc?.let { socVal ->
                    val frac = (socVal / 100f).coerceIn(0f, 1f)
                    Box(
                        Modifier
                            .fillMaxWidth()
                            .height(8.dp)
                            .clip(CircleShape)
                            .background(COUITheme.colorScheme.container8),
                    ) {
                        Box(
                            Modifier
                                .fillMaxWidth(frac)
                                .fillMaxHeight()
                                .clip(CircleShape)
                                .background(if (socVal <= 15) accentOrange else accentGreen),
                        )
                    }
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    val capSummary = when {
                        snapshot.remainingAh != null && snapshot.totalAh != null ->
                            "剩余 ${bmsFmt(snapshot.remainingAh, 1)} / ${bmsFmt(snapshot.totalAh, 1)} Ah"
                        snapshot.totalAh != null -> "总容量 ${bmsFmt(snapshot.totalAh, 1)} Ah"
                        else -> "蓝牙实时数据（已自动同步电池设置）"
                    }
                    Text(
                        capSummary,
                        style = COUITheme.textStyles.bodyXS,
                        color = COUITheme.colorScheme.labelSecondary,
                        modifier = Modifier.weight(1f),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (snapshot.rxFrames > 0 || ageSec != null) {
                        val frameInfo = buildList {
                            if (snapshot.rxFrames > 0) add("收 ${snapshot.rxFrames} 帧")
                            if (snapshot.txFrames > 0) add("发 ${snapshot.txFrames} 帧")
                            ageSec?.let { add("${it} 秒前") }
                        }.joinToString(" · ")
                        Text(frameInfo, style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelTertiary)
                    }
                }
            }
        }

        // 2. 电流 / 功率 / 压差三格电参卡片
        val currentA = snapshot.current
        val powerW = snapshot.power
        val deltaMv = snapshot.deltaVoltage?.times(1000.0)
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            BmsMiniMetricCard(
                label = "电流",
                value = bmsSignedFmt(currentA, 2),
                unit = "A",
                sub = when {
                    currentA == null -> "—"
                    currentA < -0.05 -> "充电"
                    currentA > 0.05 -> "放电"
                    else -> "静置"
                },
                valueColor = when {
                    currentA != null && currentA < -0.05 -> accentGreen
                    currentA != null && currentA > 0.05 -> accentOrange
                    else -> COUITheme.colorScheme.labelPrimary
                },
                modifier = Modifier.weight(1f),
            )
            BmsMiniMetricCard(
                label = "功率",
                value = bmsSignedFmt(powerW, 0),
                unit = "W",
                sub = when {
                    powerW == null -> "—"
                    powerW < -1.0 -> "充入/回充"
                    powerW > 1.0 -> "输出"
                    else -> "待机"
                },
                valueColor = when {
                    powerW != null && powerW < -1.0 -> accentGreen
                    powerW != null && powerW > 1.0 -> accentOrange
                    else -> COUITheme.colorScheme.labelPrimary
                },
                modifier = Modifier.weight(1f),
            )
            BmsMiniMetricCard(
                label = "压差",
                value = bmsFmt(deltaMv, 0),
                unit = "mV",
                sub = when {
                    deltaMv == null -> "—"
                    deltaMv <= 15.0 -> "一致性优秀"
                    deltaMv <= 40.0 -> "状态正常"
                    else -> "建议均衡"
                },
                valueColor = if (deltaMv != null && deltaMv > 40.0) accentOrange else COUITheme.colorScheme.labelPrimary,
                modifier = Modifier.weight(1f),
            )
        }

        // 3. MOS / 均衡状态胶囊 + 容量 / 循环 / 健康度
        val hasStatusOrCapacity = snapshot.chargeMosOn != null || snapshot.dischargeMosOn != null ||
            snapshot.balanceOn != null || snapshot.remainingAh != null || snapshot.totalAh != null ||
            snapshot.cycleCount != null || snapshot.soh != null
        if (hasStatusOrCapacity) {
            Card(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp)) {
                Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("状态与容量", style = COUITheme.textStyles.headlineXS)
                    if (snapshot.chargeMosOn != null || snapshot.dischargeMosOn != null || snapshot.balanceOn != null) {
                        Row(
                            Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            snapshot.chargeMosOn?.let { on ->
                                BmsStatusPill(if (on) "充电 MOS 开" else "充电 MOS 关", active = on, activeColor = accentGreen)
                            }
                            snapshot.dischargeMosOn?.let { on ->
                                BmsStatusPill(if (on) "放电 MOS 开" else "放电 MOS 关", active = on, activeColor = accentGreen)
                            }
                            snapshot.balanceOn?.let { on ->
                                BmsStatusPill(if (on) "均衡开" else "均衡关", active = on, activeColor = accentBlue)
                            }
                        }
                    }
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        BmsGridTile("剩余容量", bmsFmt(snapshot.remainingAh, 1), "Ah", Modifier.weight(1f))
                        BmsGridTile("总容量", bmsFmt(snapshot.totalAh, 1), "Ah", Modifier.weight(1f))
                        BmsGridTile("循环", snapshot.cycleCount?.let { "≈$it" } ?: "—", if (snapshot.cycleCount != null) "次" else "", Modifier.weight(1f))
                        BmsGridTile("健康度", snapshot.soh?.toString() ?: "—", if (snapshot.soh != null) "%" else "", Modifier.weight(1f))
                    }
                }
            }
        }

        // 4. 多路温度探头网格（MOS / 均衡 / T1..Tn）
        val tempTiles = buildList {
            snapshot.mosTemperature?.let { add("MOS" to it) }
            snapshot.balanceTemperature?.let { add("均衡" to it) }
            snapshot.sensorTemperatures.forEachIndexed { idx, t -> add("T${idx + 1}" to t) }
            if (isEmpty()) snapshot.temperature?.let { add("最高温" to it) }
        }
        if (tempTiles.isNotEmpty()) {
            val maxTemp = tempTiles.maxOfOrNull { it.second } ?: snapshot.temperature
            Card(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp)) {
                Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("温度", style = COUITheme.textStyles.headlineXS, modifier = Modifier.weight(1f))
                        maxTemp?.let {
                            Text("最高 ${bmsFmt(it, 0)}°", style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelSecondary)
                        }
                    }
                    tempTiles.chunked(4).forEach { row ->
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            row.forEach { (label, value) ->
                                BmsGridTile(label, "${bmsFmt(value, 0)}°", "", Modifier.weight(1f), centered = true)
                            }
                            repeat(4 - row.size) { Spacer(Modifier.weight(1f)) }
                        }
                    }
                }
            }
        }

        // 5. 全串单体电芯电压 4 列网格（最高橙色高亮，最低蓝色高亮）
        val cells = snapshot.cellVoltages
        if (cells.isNotEmpty()) {
            val maxV = cells.maxOrNull() ?: 0.0
            val minV = cells.minOrNull() ?: 0.0
            val avgV = cells.sum() / cells.size
            val diffMv = round((maxV - minV) * 1000.0).toInt()
            Card(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 16.dp)) {
                Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("单体电压 (${cells.size} 串)", style = COUITheme.textStyles.headlineXS, modifier = Modifier.weight(1f))
                        Text(
                            "平均 ${bmsFmt(avgV, 3)} V · 压差 $diffMv mV",
                            style = COUITheme.textStyles.bodyXS,
                            color = COUITheme.colorScheme.labelSecondary,
                        )
                    }
                    cells.chunked(4).forEachIndexed { rowIdx, row ->
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            row.forEachIndexed { colIdx, volt ->
                                val cellIndex = rowIdx * 4 + colIdx + 1
                                val isMax = abs(volt - maxV) < 0.0005 && maxV - minV >= 0.001
                                val isMin = abs(volt - minV) < 0.0005 && maxV - minV >= 0.001
                                val textColor = when {
                                    isMax -> accentOrange
                                    isMin -> accentBlue
                                    else -> COUITheme.colorScheme.labelPrimary
                                }
                                Column(
                                    Modifier
                                        .weight(1f)
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(COUITheme.colorScheme.container8)
                                        .padding(vertical = 8.dp, horizontal = 4.dp),
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    Text(
                                        cellIndex.toString(),
                                        style = COUITheme.textStyles.bodyXS,
                                        color = COUITheme.colorScheme.labelTertiary,
                                    )
                                    Text(
                                        bmsFmt(volt, 3),
                                        style = COUITheme.textStyles.bodyM,
                                        color = textColor,
                                        fontWeight = if (isMax || isMin) FontWeight.SemiBold else FontWeight.Medium,
                                        textAlign = TextAlign.Center,
                                        maxLines = 1,
                                    )
                                }
                            }
                            repeat(4 - row.size) { Spacer(Modifier.weight(1f)) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun BmsMiniMetricCard(
    label: String,
    value: String,
    unit: String,
    sub: String,
    valueColor: Color,
    modifier: Modifier = Modifier,
) {
    Card(modifier) {
        Column(Modifier.fillMaxWidth().padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(label, style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelSecondary)
            Row(verticalAlignment = Alignment.Bottom) {
                Text(value, style = COUITheme.textStyles.headlineS, color = valueColor, fontWeight = FontWeight.SemiBold, maxLines = 1)
                if (unit.isNotBlank() && value != "—") {
                    Text(" $unit", style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelSecondary, modifier = Modifier.padding(bottom = 2.dp))
                }
            }
            Text(sub, style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelTertiary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
private fun BmsStatusPill(text: String, active: Boolean, activeColor: Color) {
    Box(
        Modifier
            .clip(CircleShape)
            .background(if (active) activeColor.copy(alpha = 0.16f) else COUITheme.colorScheme.container8)
            .padding(horizontal = 10.dp, vertical = 5.dp),
    ) {
        Text(
            text,
            style = COUITheme.textStyles.bodyXS,
            color = if (active) activeColor else COUITheme.colorScheme.labelSecondary,
            fontWeight = if (active) FontWeight.Medium else FontWeight.Normal,
        )
    }
}

@Composable
private fun BmsGridTile(
    label: String,
    value: String,
    unit: String,
    modifier: Modifier = Modifier,
    centered: Boolean = false,
) {
    Column(
        modifier
            .clip(RoundedCornerShape(10.dp))
            .background(COUITheme.colorScheme.container8)
            .padding(horizontal = 8.dp, vertical = 9.dp),
        horizontalAlignment = if (centered) Alignment.CenterHorizontally else Alignment.Start,
        verticalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Text(label, style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Row(verticalAlignment = Alignment.Bottom) {
            Text(value, style = COUITheme.textStyles.bodyM, fontWeight = FontWeight.SemiBold, maxLines = 1)
            if (unit.isNotBlank() && value != "—") {
                Text(" $unit", style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelSecondary)
            }
        }
    }
}

private fun bmsFmt(value: Double?, digits: Int): String {
    if (value == null || !value.isFinite()) return "—"
    var factor = 1.0
    repeat(digits) { factor *= 10.0 }
    val scaled = round(value * factor).toLong()
    if (digits == 0) return scaled.toString()
    val neg = scaled < 0
    val absScaled = abs(scaled)
    val divisor = factor.toLong()
    val whole = absScaled / divisor
    val frac = (absScaled % divisor).toString().padStart(digits, '0')
    return (if (neg) "-" else "") + "$whole.$frac"
}

private fun bmsSignedFmt(value: Double?, digits: Int): String {
    if (value == null || !value.isFinite()) return "—"
    return bmsFmt(value, digits)
}
