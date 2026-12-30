package io.github.lswlc33.zeehocoui.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.github.lswlc33.zeehocoui.data.*
import io.github.lswlc33.zeehocoui.battery.BatteryHistoryState
import io.github.lswlc33.zeehocoui.battery.batteryHistorySnapshot
import io.github.lswlc33.zeehocoui.resources.*
import io.github.lswlc33.zeehoshared.batteryNumber
import io.github.suqi8.coui.kmp.basic.*
import io.github.suqi8.coui.kmp.layout.DialogButtonBar
import io.github.suqi8.coui.kmp.layout.DialogButtonBarAction
import io.github.suqi8.coui.kmp.preference.SliderPreference
import io.github.suqi8.coui.kmp.preference.SwitchPreference
import io.github.suqi8.coui.kmp.theme.COUITheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import org.jetbrains.compose.resources.stringResource
import kotlin.math.round

/** Load the local pack only on demand; opening settings does not visit History or refresh the cloud. */
@Composable
internal fun HomeBatterySettings(
    show: Boolean, state: AppState, repository: AppRepository, host: HistoryHostPort?,
    onDismiss: () -> Unit, onSaved: () -> Unit,
) {
    val identity = state.historyIdentity()
    var snapshot by remember(identity, host, show) {
        mutableStateOf(BatteryHistoryState(loading = show, localAnalysisAvailable = false))
    }
    LaunchedEffect(identity, host, show) {
        if (!show || identity == null || host == null || !repository.featureIdentityCurrent(identity)) return@LaunchedEffect
        val result = try { host.read(HistoryReadRequest(identity, includeAnalysis = true)) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }
        if (repository.featureIdentityCurrent(identity)) {
            snapshot = batteryHistorySnapshot(state, "24h", result, loading = false,
                error = result?.identity != identity, nowMs = kotlin.time.Clock.System.now().toEpochMilliseconds())
        }
    }
    AndroidRideBatterySettings(show, snapshot, identity, repository, host, onDismiss, onSaved)
}

/** Common editor, backed by the same native nominal/series/dual transaction plus Z-Link charge-time correction. */
@Composable
internal fun AndroidRideBatterySettings(
    show: Boolean,
    state: BatteryHistoryState,
    identity: AppFeatureIdentity?,
    repository: AppRepository,
    host: HistoryHostPort?,
    onDismiss: () -> Unit,
    onSaved: () -> Unit,
) {
    val nominal = state.analysis.nominal
    var voltage by remember(identity, show, nominal) { mutableStateOf(nominal.batteryNumber("v")?.toString().orEmpty()) }
    var capacity by remember(identity, show, nominal) { mutableStateOf(nominal.batteryNumber("ah")?.toString().orEmpty()) }
    var series by remember(identity, show, nominal) { mutableStateOf(nominal.batteryNumber("series")?.toInt()?.toString().orEmpty()) }
    var dual by remember(identity, show, state.analysis.scale) { mutableStateOf(state.analysis.scale == 2) }
    var chargeTimeData by remember(identity, show) { mutableStateOf<ChargeTimeReadout?>(null) }
    var chargeCorrectionEnabled by remember(identity, show) { mutableStateOf(true) }
    var chargeTimeScale by remember(identity, show) { mutableStateOf(1.0) }
    var chargeTimeLoaded by remember(identity, show) { mutableStateOf(false) }
    var busy by remember(identity, show) { mutableStateOf(false) }
    var failed by remember(identity, show) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val ready = !state.loading && !state.error && (state.localAnalysisAvailable || chargeTimeData != null)
    val spec = historyBatterySpec(voltage, capacity, series, dual)
    val chargePref = ChargeTimePreferences(enabled = chargeCorrectionEnabled, scale = chargeTimeScale)
    val active = rememberUpdatedState(show)

    LaunchedEffect(identity, host, show) {
        val capture = identity
        if (!show || capture == null || host == null || !repository.featureIdentityCurrent(capture)) return@LaunchedEffect
        val readout = try { host.chargeTimeReadout(capture) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }
        if (active.value && repository.featureIdentityCurrent(capture) && readout?.identity == capture) {
            chargeTimeData = readout
            if (!chargeTimeLoaded) {
                chargeCorrectionEnabled = readout.preferences.enabled
                chargeTimeScale = readout.preferences.scale
                chargeTimeLoaded = true
            }
        }
    }

    // 实时联动计算当前额定能量（kWh）：手填/自动同步的铭牌优先，否则回退已持久化的 BMS 档案能量
    val draftKwh = remember(voltage, capacity, dual, chargeTimeData?.ratedKwh) {
        val v = voltage.trim().toDoubleOrNull()?.takeIf { it.isFinite() && it in 1.0..160.0 }
        val ah = capacity.trim().toDoubleOrNull()?.takeIf { it.isFinite() && it in 0.1..5000.0 }
        if (v != null && ah != null) (v * ah * (if (dual) 2.0 else 1.0)) / 1000.0
        else chargeTimeData?.ratedKwh
    }

    CouiBottomSheet(show = show, title = stringResource(Res.string.bsh_settings), onDismiss = { if (!busy) onDismiss() }) {
        // 1. Z-Link 同款额定能量总览卡片（kWh）
        Card(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp)) {
            Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Row(Modifier.weight(1f), verticalAlignment = Alignment.Bottom) {
                        Text(
                            draftKwh?.let { androidRideNumber(it, 2) } ?: "—",
                            style = COUITheme.textStyles.displayS,
                            fontWeight = FontWeight.SemiBold,
                        )
                        Text(
                            " kWh",
                            style = COUITheme.textStyles.bodyM,
                            color = COUITheme.colorScheme.labelSecondary,
                            modifier = Modifier.padding(bottom = 4.dp),
                        )
                    }
                    Box(
                        Modifier
                            .clip(CircleShape)
                            .background(COUITheme.colorScheme.primary.copy(alpha = 0.14f))
                            .padding(horizontal = 10.dp, vertical = 4.dp),
                    ) {
                        Text("额定能量", style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.primary, fontWeight = FontWeight.Medium)
                    }
                }
                Text(
                    "这个总能量主要给充电剩余时间用；续航自学习在刚起步那几公里也会拿它算一个参考值，免得数跳。",
                    style = COUITheme.textStyles.bodyXS,
                    color = COUITheme.colorScheme.labelSecondary,
                )
            }
        }

        // 2. 续航来源与自学习进度
        BatteryChargeRangeSettings(show, identity, repository, host, onSaved)

        if (state.loading) {
            LoadingPlaceholder(height = 96.dp)
            return@CouiBottomSheet
        }
        if (state.error) Text(stringResource(Res.string.ios_error_read), Modifier.padding(horizontal = 20.dp))

        // 3. 铭牌参数（连上蚂蚁保护板后会自动覆写并持久化，也可按需微调）
        Text(stringResource(Res.string.bsh_spec_note), Modifier.padding(horizontal = 20.dp, vertical = 10.dp),
            style = COUITheme.textStyles.bodyS, color = COUITheme.colorScheme.labelSecondary)
        InputView(value = voltage, onValueChange = { voltage = it.take(32) }, title = stringResource(Res.string.bsh_rated_voltage),
            enabled = !busy, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp))
        InputView(value = capacity, onValueChange = { capacity = it.take(32) }, title = stringResource(Res.string.bsh_rated_capacity),
            enabled = !busy, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp))
        InputView(value = series, onValueChange = { series = it.take(3) }, title = stringResource(Res.string.bsh_series),
            enabled = !busy, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp))
        Card(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp)) { CardListGroup {
            item { SwitchPreference(title = stringResource(Res.string.bsh_dual), summary = stringResource(Res.string.bsh_dual_note),
                checked = dual, enabled = !busy, onCheckedChange = { dual = it }) }
        } }

        // 4. Z-Link 同款「充电时间修正」开关与实时学习状态
        Card(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp)) {
            Column(Modifier.fillMaxWidth()) {
                CardListGroup {
                    item {
                        SwitchPreference(
                            title = "充电时间修正",
                            summary = "按本机充电记录推算",
                            checked = chargeCorrectionEnabled,
                            enabled = !busy,
                            onCheckedChange = { chargeCorrectionEnabled = it },
                        )
                    }
                }
                if (chargeCorrectionEnabled) {
                    val ct = chargeTimeData
                    val line1 = when {
                        ct != null && ct.calibratedSpanPct > 0 && ct.efficiencyPct != null ->
                            "已校准 ${ct.calibratedSpanPct}% 的电量区间，充入效率约 ${ct.efficiencyPct}%。"
                        ct != null && ct.calibratedSpanPct > 0 ->
                            "已校准 ${ct.calibratedSpanPct}% 的电量区间，充入效率暂按默认 105% 推算。"
                        else ->
                            "暂无本机充电记录，暂按额定能量与实时功率推算；充满一两次后会自动校准效率。"
                    }
                    val line2 = if (ct?.hasCvCurve == true) {
                        "已掌握 85% 以上恒压段降功率曲线，全程按本车实测特性估算。"
                    } else {
                        "还没遇到恒压段（电量没越过 85% 左右），后半段暂时用默认曲线；再充满一两次就会跟上这台车的实际。"
                    }
                    Column(
                        Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, bottom = 14.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Text(line1, style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelSecondary)
                        Text(line2, style = COUITheme.textStyles.bodyXS, color = COUITheme.colorScheme.labelTertiary)
                    }
                }
            }
        }

        // 5. Z-Link 同款「时间校准」倍率滑块（×0.50 ~ ×2.00，默认 ×1.00）
        Card(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp)) {
            CardListGroup {
                item {
                    SliderPreference(
                        title = "时间校准",
                        summary = "不动，原值直接显示。车机报短了往右拖，报长了往左拖。",
                        value = chargeTimeScale.toFloat(),
                        valueRange = 0.50f..2.00f,
                        valueText = "× " + androidRideNumber(chargeTimeScale, 2),
                        enabled = !busy,
                        onValueChange = { raw ->
                            val snapped = (round(raw.toDouble() * 20.0) / 20.0).coerceIn(0.50, 2.00)
                            chargeTimeScale = snapped
                        },
                    )
                }
            }
        }

        // 6. 清空电池参数快捷按钮
        Button(
            onClick = {
                voltage = ""
                capacity = ""
                series = ""
                dual = false
                chargeTimeScale = 1.0
            },
            enabled = !busy && (voltage.isNotBlank() || capacity.isNotBlank() || series.isNotBlank() || dual || chargeTimeScale != 1.0),
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp),
            minHeight = 42.dp,
            colors = ButtonDefaults.buttonColors(
                color = COUITheme.colorScheme.secondaryButton,
                contentColor = COUITheme.colorScheme.labelPrimary,
            ),
        ) {
            Text("清空电池参数", style = COUITheme.textStyles.bodyM)
        }

        if (spec == null || failed) Text(stringResource(if (failed) Res.string.bsh_save_failed else Res.string.bsh_invalid),
            Modifier.padding(horizontal = 20.dp, vertical = 8.dp), style = COUITheme.textStyles.bodyS)

        DialogButtonBar(negative = DialogButtonBarAction(stringResource(Res.string.ride_parity_cancel), enabled = !busy, onClick = onDismiss),
            positive = DialogButtonBarAction(stringResource(Res.string.bsh_save), enabled = ready && spec != null && chargePref.valid && !busy && identity != null && host != null,
                recommended = true) {
                val capture = identity
                if (active.value && ready && spec != null && chargePref.valid && capture != null && host != null && repository.featureIdentityCurrent(capture)) {
                    busy = true
                    scope.launch {
                        try {
                            val savedSpec = host.saveBatterySpec(capture, spec)
                            val savedCharge = if (chargeTimeData != null) host.saveChargeTimePreferences(capture, chargePref) else true
                            val saved = savedSpec && savedCharge
                            if (active.value && repository.featureIdentityCurrent(capture)) {
                                failed = !saved
                                if (saved) { onSaved(); onDismiss() }
                            }
                        } catch (cancelled: CancellationException) { throw cancelled }
                        catch (_: Exception) { if (active.value && repository.featureIdentityCurrent(capture)) failed = true }
                        finally { if (active.value && repository.featureIdentityCurrent(capture)) busy = false }
                    }
                }
            })
    }
}
