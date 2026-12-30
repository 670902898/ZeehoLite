@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class, kotlinx.cinterop.BetaInteropApi::class)

package io.github.lswlc33.zeehocoui.platform

import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.*
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import org.jetbrains.skia.Image as SkiaImage
import platform.CoreGraphics.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.UIKitView
import io.github.lswlc33.zeehocoui.data.*
import io.github.lswlc33.zeehocoui.ui.*
import io.github.lswlc33.zeehoshared.BatteryAnalysis
import io.github.lswlc33.zeehoshared.BatteryHistory
import io.github.lswlc33.zeehoshared.BatteryRecord
import io.github.lswlc33.zeehoshared.SharedChargeLog
import io.github.lswlc33.zeehoshared.batteryNumber
import kotlinx.cinterop.*
import kotlinx.serialization.json.*
import platform.CoreLocation.*
import platform.Foundation.*
import platform.MapKit.*
import platform.UIKit.*
import io.github.suqi8.coui.kmp.theme.COUITheme
import platform.darwin.NSObject
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume
import kotlin.math.*

private const val LEDGER_RETENTION_MS = 31L * 24L * 60L * 60L * 1000L
private const val MAX_RECORDS = 100_000

private fun NSData.toWidgetHistoryBytes(): ByteArray {
    val length = length.toInt()
    if (length <= 0) return ByteArray(0)
    val bytes = ByteArray(length)
    bytes.usePinned { platform.posix.memcpy(it.addressOf(0), this@toWidgetHistoryBytes.bytes, this@toWidgetHistoryBytes.length) }
    return bytes
}

/**
 * iOS implementation of [HistoryHostPort]:
 * - Native Apple MapKit ([MKMapView]) keeps service GCJ-02 coordinates on China basemaps.
 * - CoreLocation one-shot positioning for "My location" / "Both" modes.
 * - Native navigation handoff (Apple Maps / Amap / Baidu / Tencent / Google).
 * - Local sample ledger & battery spec / range preference persistence in NSUserDefaults,
 *   allowing background keep-alive charging observations to feed battery analysis.
 */
public class IosHistoryHostPort(
    private val repository: AppRepository,
    appGroupIdentifier: String? = null,
    private val externalBmsSnapshot: () -> DeviceExternalSnapshot? = { null },
) : HistoryHostPort {
    private val widgetAppGroupIdentifier = appGroupIdentifier?.trim()?.takeIf { it.startsWith("group.") }
    private val defaults = NSUserDefaults.standardUserDefaults
    private val json = Json { ignoreUnknownKeys = true }
    private val chargeLog = SharedChargeLog()
    private var lastBmsLedgerAtMs: Long = 0L
    private var lastBmsLedgerSoc: Int? = null
    internal var onRangePreferenceChanged: (() -> Unit)? = null

    /** One local ledger per verified account, vehicle membership owner and VIN. Legacy VIN-only rows never migrate. */
    private data class IosLedgerScope(val accountId: String, val ownerAccountId: String, val vin: String) {
        val key: String = JsonArray(listOf(JsonPrimitive(accountId), JsonPrimitive(ownerAccountId), JsonPrimitive(vin))).toString()
    }

    /** Only values confirmed in the current repository state are recorded; the model never supplies them. */
    private data class IosObservation(
        val timeMs: Long, val soc: Int?, val voltage: Double?, val currentA: Double?, val temperatureC: Int?,
        val charging: Int, val powered: Int, val odo: Int, val chargedMin: Int,
    )

    private data class IosTelemetry(
        val timeMs: Long, val soc: Double?, val voltage: Double?, val temperatureC: Double?,
    )

    private fun normVin(vin: String): String = vin.trim().uppercase()
    private fun nowMillis(): Long = (NSDate().timeIntervalSince1970 * 1000.0).toLong()
    private fun ledgerKey(scope: IosLedgerScope): String = "zeehocoui.ios.ledger.v2." + scope.key
    private fun specKey(scope: IosLedgerScope): String = "zeehocoui.ios.battery_spec.v2." + scope.key
    private fun legacySpecKey(vin: String): String = "zeehocoui.ios.battery_spec.v1." + normVin(vin)
    private fun rangeKey(scope: IosLedgerScope): String = "zeehocoui.ios.range_pref.v2." + scope.key
    private fun legacyRangeKey(vin: String): String = "zeehocoui.ios.range_pref.v1." + normVin(vin)
    private fun samplesKey(vin: String): String = "zeehocoui.ios.samples.v1." + normVin(vin)
    private fun chargeLedgerKey(scope: IosLedgerScope): String = "zeehocoui.ios.charge_ledger.v2." + scope.key
    private fun telemetryKey(scope: IosLedgerScope): String = "zeehocoui.ios.telemetry.v2." + scope.key
    private fun bmsProfileKey(scope: IosLedgerScope): String = "zeehocoui.ios.bms_profile.v1." + scope.key
    private fun chargeTimeKey(scope: IosLedgerScope): String = "zeehocoui.ios.charge_time_pref.v1." + scope.key

    private fun importWidgetHistory(scope: IosLedgerScope, now: Long) {
        val defaults = widgetAppGroupIdentifier?.let { NSUserDefaults(suiteName = it) } ?: return
        val active = defaults.stringForKey("zeehocoui.ios.widget-history.active-owner.v1") ?: return
        val ownerHash = repository.state.value.account?.let { account ->
            val vehicle = repository.state.value.vehicle ?: return@let null
            val owner = repository.state.value.accounts.firstOrNull { it.id == vehicle.ownerAccountId } ?: return@let null
            IosAppPlatform().digest("SHA-256", (account.id + "\u0000" + owner.id + "\u0000" + owner.userid + "\u0000" + vehicle.vin).encodeToByteArray())
                .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
        } ?: return
        val expected = ownerHash + "." + active.substringAfterLast('.')
        if (active != expected || active.substringBefore('.') != ownerHash) return
        val data = defaults.objectForKey("zeehocoui.ios.widget-history.v1") as? NSData ?: return
        val raw = data.toWidgetHistoryBytes()
        val rows = runCatching { json.parseToJsonElement(raw.decodeToString()).jsonArray }.getOrNull() ?: return
        val ledger = loadLedger(scope).toMutableList()
        val telemetry = loadTelemetry(scope).toMutableList()
        var telemetryDirty = false
        for (item in rows) {
            val obj = item.jsonObject
            if (obj.text("ownerID") != active) continue
            val t = (obj["sampledAt"] as? JsonPrimitive)?.longOrNull ?: continue
            if (t !in 1..now || t < now - LEDGER_RETENTION_MS) continue
            val voltage = obj.number("voltage")?.takeIf { it in 1.0..160.0 }
            val current = iosHistoryCorrectedCurrent(voltage, obj.number("current"), obj.number("power"))
            val socDouble = obj.number("socPercent")?.takeIf { it in 0.0..100.0 }
            val tempC = obj.number("temperature")?.takeIf { it in -50.0..150.0 }
            if ((socDouble != null || voltage != null) && telemetry.none { it.timeMs == t }) {
                telemetry += IosTelemetry(t, socDouble, voltage, tempC)
                telemetryDirty = true
            }
            val soc = socDouble?.roundToInt() ?: continue
            val v = voltage ?: continue
            val a = current ?: continue
            val w = obj.number("power")?.takeIf { it.isFinite() && it != 0.0 } ?: (v * a)
            val chargeState = (obj["chargeState"] as? JsonPrimitive)?.doubleOrNull?.toInt() ?: -1
            val record = BatteryRecord(t, v, a, w, soc, state = chargeState.takeIf { it in 0..2 } ?: -1,
                powered = if (chargeState in 1..2) 1 else -1,
                odo = obj.number("totalMileKm")?.takeIf { it >= 0 }?.let { (it * 1000).roundToInt() } ?: -1)
            if (!record.valid(now) || ledger.any { it.t == record.t }) continue
            val previous = ledger.lastOrNull()
            if (previous == null || BatteryHistory.wanted(previous, record)) ledger.add(record)
        }
        if (ledger.isNotEmpty()) saveLedger(scope, trim(ledger.sortedBy { it.t }, now))
        if (telemetryDirty) saveTelemetryRows(scope, telemetry.filter { it.timeMs in (now - LEDGER_RETENTION_MS)..now }.sortedBy { it.timeMs }.takeLast(MAX_RECORDS))
    }

    private fun scopeOf(state: AppState): Pair<AppFeatureIdentity, IosLedgerScope>? {
        if (state.error.isNotBlank()) return null
        val account = state.account ?: return null
        val vehicle = state.vehicle ?: return null
        if (state.selectedVin.isBlank() || vehicle.vin.isBlank()) return null
        val vin = normVin(vehicle.vin)
        if (vin != normVin(state.selectedVin) || state.selectedVehicleAccountId != vehicle.ownerAccountId) return null
        val owner = state.accounts.firstOrNull { it.id == vehicle.ownerAccountId } ?: return null
        return AppFeatureIdentity(account.id, owner.id, state.selectedVin, state.accountEpoch, state.vehicleEpoch) to
            IosLedgerScope(account.id, owner.id, state.selectedVin)
    }

    private fun scopeOf(identity: AppFeatureIdentity): IosLedgerScope? {
        val vin = normVin(identity.vin)
        if (identity.accountId.isBlank() || identity.ownerAccountId.isBlank() || vin.isEmpty()) return null
        return IosLedgerScope(identity.accountId, identity.ownerAccountId, vin)
    }

    override fun projectionNavigationPreferences(): ProjectionNavigationPreferences {
        val defaults = ProjectionNavigationPreferences()
        val orientation = NSUserDefaults.standardUserDefaults.stringForKey("zeehocoui.projection_navigation.orientation")
            ?.let { value -> ProjectionFullscreenOrientation.entries.firstOrNull { it.name.equals(value, true) } } ?: defaults.orientation
        val themeKey = "zeehocoui.projection_navigation.theme"
        val theme = if (NSUserDefaults.standardUserDefaults.objectForKey(themeKey) == null) defaults.theme else NSUserDefaults.standardUserDefaults.integerForKey(themeKey).toInt().coerceIn(0, 2)
        val mode = NSUserDefaults.standardUserDefaults.stringForKey("zeehocoui.projection_navigation.mode")
            ?.let { value -> ProjectionNavMode.entries.firstOrNull { it.name.equals(value, true) } } ?: defaults.mode
        val width = NSUserDefaults.standardUserDefaults.integerForKey("zeehocoui.projection_navigation.width").toInt().takeIf { it in 320..3840 } ?: defaults.width
        val height = NSUserDefaults.standardUserDefaults.integerForKey("zeehocoui.projection_navigation.height").toInt().takeIf { it in 240..2160 } ?: defaults.height
        return ProjectionNavigationPreferences(orientation, theme, mode, width, height)
    }

    override fun saveProjectionNavigationPreferences(value: ProjectionNavigationPreferences) {
        NSUserDefaults.standardUserDefaults.apply {
            setObject(value.orientation.name, forKey = "zeehocoui.projection_navigation.orientation")
            setInteger(value.theme.coerceIn(0, 2).toLong(), forKey = "zeehocoui.projection_navigation.theme")
            setObject(value.mode.name, forKey = "zeehocoui.projection_navigation.mode")
            setInteger(value.width.coerceIn(320, 3840).toLong(), forKey = "zeehocoui.projection_navigation.width")
            setInteger(value.height.coerceIn(240, 2160).toLong(), forKey = "zeehocoui.projection_navigation.height")
        }
    }

    private fun finite(value: Double?): Double? = value?.takeIf { it.isFinite() }

    private fun chargingOf(obj: JsonObject?): Int? = iosHistoryChargeState(obj)

    private fun JsonObject.intOrNull(key: String): Int? = (get(key) as? JsonPrimitive)?.doubleOrNull?.toInt()

    private fun lockOf(obj: JsonObject?): Int? = obj?.let { (it["lock"] as? JsonPrimitive)?.doubleOrNull?.toInt() }


/** Mirrors the shared charge-state contract at the iOS raw-response boundary. */
internal fun iosHistoryChargeState(obj: JsonObject?): Int? {
    if (obj == null) return null
    (obj["charging"] as? JsonPrimitive)?.booleanOrNull?.let { return if (it) 1 else 0 }
    for (key in listOf("chargeState", "chargeStatus", "chargingStatus", "chargeCode")) {
        val value = (obj[key] as? JsonPrimitive)?.doubleOrNull ?: continue
        when (value) {
            1.0 -> return 1
            2.0 -> return 2
            0.0 -> return 0
        }
    }
    val text = listOf("chargeStateStr", "chargeText", "chargeStatusText", "chargeStateDesc")
        .firstNotNullOfOrNull { key -> (obj[key] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() } }
        ?: return null
    return when {
        text.contains("充满") || text.contains("full", ignoreCase = true) -> 2
        text.contains("充电") || text.contains("charg", ignoreCase = true) -> 1
        else -> 0
    }
}

internal fun iosHistoryCorrectedCurrent(voltage: Double?, current: Double?, declaredPower: Double?): Double? {
    val v = voltage?.takeIf { it.isFinite() && it > 0.0 }
    val p = declaredPower?.takeIf { it.isFinite() && it != 0.0 }
    val a = current?.takeIf { it.isFinite() }
    if (p != null && v != null && (a == null || kotlin.math.abs(v * a - p) > kotlin.math.abs(p) * 0.2)) {
        return kotlin.math.round(p / v * 10.0) / 10.0
    }
    return a
}

internal fun iosHistoryChargedMinutes(text: String?): Int? {
    val match = Regex("^(?:(\\d+)\\s*h)?\\s*(\\d+)\\s*min$", RegexOption.IGNORE_CASE)
        .matchEntire(text?.trim().orEmpty()) ?: return null
    val hours = match.groupValues[1].toIntOrNull() ?: 0
    val minutes = match.groupValues[2].toIntOrNull() ?: return null
    return (hours * 60 + minutes).takeIf { it in 1..65534 }
}

    private fun observation(state: AppState): IosObservation? {
        val status = state.status ?: return null
        val now = nowMillis()
        val homeReply = state.responses["vehicle_home"]?.takeIf { it.live }
        val batteryReply = state.responses["battery_info"]?.takeIf { it.live }
        if (homeReply == null && batteryReply == null) return null
        val homeAt = homeReply?.receivedAt ?: 0L
        val batteryAt = batteryReply?.receivedAt ?: 0L
        val observedAt = maxOf(homeAt, batteryAt).takeIf { it > 0 } ?: status.observedAt
        if (observedAt !in 1..(now + 60_000L) || observedAt < now - LEDGER_RETENTION_MS) return null
        // A state update may contain one fresh endpoint and one retained live reply. Read the
        // fields from the endpoint that supplied this sample's timestamp, avoiding mixed clocks.
        val home = homeReply?.obj()?.takeIf { homeAt == observedAt }
        val battery = batteryReply?.obj()?.takeIf { batteryAt == observedAt }
        val cell = (battery?.get("batteryInfoList") as? JsonArray)?.firstOrNull() as? JsonObject
        fun metric(vararg keys: String): Double? = battery?.num(*keys) ?: cell?.num(*keys) ?: home?.num(*keys)
        val rawVoltage = metric("voltage", "bmsVoltage")?.takeIf { it in 1.0..160.0 }
        val declaredPower = metric("power", "batteryPower")?.takeIf { it.isFinite() && it != 0.0 }
        val currentA = iosHistoryCorrectedCurrent(rawVoltage, metric("current"), declaredPower)
        val tempValue = metric("batteryTemp", "temp")?.takeIf { it != 0.0 && it in -50.0..150.0 }
        val soc = (home?.num("bmssoc") ?: battery?.num("bmssoc") ?: cell?.num("bmssoc", "soc"))
            ?.takeIf { it in 0.0..100.0 }?.let { kotlin.math.round(it).toInt() }
        val charging = iosHistoryChargeState(cell) ?: iosHistoryChargeState(battery) ?: iosHistoryChargeState(home) ?: -1
        val powered = when (charging) {
            1, 2 -> 1
            else -> when (lockOf(home)) { 0 -> 1; 1 -> 0; else -> -1 }
        }
        val mileageKm = home?.num("totalRideMile", "totalMileage", "mileage")
        val chargedMin = iosHistoryChargedMinutes(home?.text("chargeTimeString"))
        val odo = mileageKm?.takeIf { it >= 0.0 && it <= Int.MAX_VALUE / 1000.0 }
            ?.let { kotlin.math.round(it * 1000.0).toInt() } ?: -1
        if (soc == null && rawVoltage == null && currentA == null && tempValue == null && charging < 0 && odo < 0) return null
        return IosObservation(observedAt, soc, rawVoltage, currentA, tempValue?.let { kotlin.math.round(it).toInt() }, charging, powered, odo, chargedMin ?: -1)
    }

    private fun loadTelemetry(scope: IosLedgerScope): List<IosTelemetry> {
        val raw = defaults.stringForKey(telemetryKey(scope)) ?: return emptyList()
        val rows = runCatching { json.parseToJsonElement(raw) as? JsonArray }.getOrNull() ?: return emptyList()
        return rows.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val time = (obj["t"] as? JsonPrimitive)?.longOrNull ?: return@mapNotNull null
            IosTelemetry(time, (obj["soc"] as? JsonPrimitive)?.doubleOrNull,
                (obj["v"] as? JsonPrimitive)?.doubleOrNull, (obj["temp"] as? JsonPrimitive)?.doubleOrNull)
        }.sortedBy { it.timeMs }
    }

    private fun saveTelemetryRows(scope: IosLedgerScope, rows: List<IosTelemetry>) {
        defaults.setObject(buildJsonArray { rows.forEach { row ->
            add(buildJsonObject {
                put("t", row.timeMs)
                row.soc?.let { put("soc", it) }
                row.voltage?.let { put("v", it) }
                row.temperatureC?.let { put("temp", it) }
            })
        } }.toString(), forKey = telemetryKey(scope))
        defaults.synchronize()
    }

    private fun saveTelemetry(scope: IosLedgerScope, value: IosObservation, now: Long) {
        val telemetry = IosTelemetry(value.timeMs, value.soc?.toDouble(), value.voltage, value.temperatureC?.toDouble())
        if (telemetry.soc == null && telemetry.voltage == null && telemetry.temperatureC == null) return
        val existing = loadTelemetry(scope)
        val previous = existing.lastOrNull()
        if (previous != null && telemetry.timeMs <= previous.timeMs) return
        val rows = (existing + telemetry).filter { it.timeMs >= now - LEDGER_RETENTION_MS }.takeLast(MAX_RECORDS)
        saveTelemetryRows(scope, rows)
    }

    private fun chargeOwner(scope: IosLedgerScope): JsonObject = buildJsonObject {
        put("ownerId", scope.ownerAccountId)
        put("ownerUid", scope.accountId)
        put("vin", scope.vin)
        put("revision", 0)
        put("clearAt", 0)
    }

    private fun loadChargeLedger(scope: IosLedgerScope): JsonObject {
        val raw = defaults.stringForKey(chargeLedgerKey(scope))
        if (raw != null) return runCatching { json.parseToJsonElement(raw) as JsonObject }.getOrElse {
            json.parseToJsonElement(chargeLog.createJSON(chargeOwner(scope).toString())) as JsonObject
        }
        return json.parseToJsonElement(chargeLog.createJSON(chargeOwner(scope).toString())) as JsonObject
    }

    private fun saveChargeLedger(scope: IosLedgerScope, ledger: JsonObject) {
        defaults.setObject(ledger.toString(), forKey = chargeLedgerKey(scope))
        defaults.synchronize()
    }

    private fun recordChargeState(scope: IosLedgerScope, state: Int, at: Long, now: Long) {
        if (state !in 0..2 || at !in 1..now) return
        val ledger = loadChargeLedger(scope)
        if ((ledger["state"] as? JsonPrimitive)?.doubleOrNull?.toInt() == state) return
        val event = buildJsonObject { put("type", "state"); put("state", state); put("at", at) }
        runCatching { chargeLog.reduceJSON(ledger.toString(), event.toString(), now) }.getOrNull()?.let { raw ->
            saveChargeLedger(scope, json.parseToJsonElement(raw) as JsonObject)
        }
    }

    private fun chargeHistory(scope: IosLedgerScope, records: List<BatteryRecord>, now: Long): JsonObject? {
        val points = buildJsonArray { records.filter { it.state == 1 && it.valid(now) }.sortedBy { it.t }.forEach { add(it.point()) } }
        val base = runCatching { chargeLog.hydrateJSON(loadChargeLedger(scope).toString(), points.toString(), now) }.getOrNull()?.let { raw ->
            json.parseToJsonElement(raw) as? JsonObject
        } ?: buildJsonObject {
            put("sessions", JsonArray(emptyList()))
        }
        return applyZLinkChargeEta(scope, records, base, now)
    }

    /** 用 Z-Link 充电时间自学习修正 + 用户倍率滑块覆写当前充电会话的 ETA（同时服务首页充电卡与充电详情页）。 */
    private fun applyZLinkChargeEta(
        scope: IosLedgerScope,
        records: List<BatteryRecord>,
        base: JsonObject,
        now: Long,
    ): JsonObject {
        val pref = loadChargeTimePref(scope)
        val st = repository.state.value
        val home = st.responses["vehicle_home"]?.takeIf { it.ok }?.obj()
        val battery = st.responses["battery_info"]?.takeIf { it.ok }?.obj()
        val liveBms = externalBmsSnapshot()?.takeIf {
            it.connected && !it.stale && it.lastDataAtMs > 0L && now - it.lastDataAtMs <= 15_000L
        }
        val isCharging = when (liveBms?.chargeState) {
            "CHARGING" -> true
            "DISCHARGING" -> false
            else -> chargingOf(home) == 1
        }
        val existingCurrent = base["current"] as? JsonObject
        val activeCurrent = existingCurrent?.takeIf { it.text("ended") == "false" }
        if (activeCurrent == null && !isCharging) return base

        val totalWh = resolveBatteryTotalWh(scope, liveBms)
        val calibration = ZLinkChargeTimeLearner.calibrate(records, totalWh, now)
        val soc = liveBms?.soc?.toDouble() ?: st.status?.soc
        val livePowerW = liveBms?.power?.takeIf { it.isFinite() && kotlin.math.abs(it) >= 20.0 }?.let { kotlin.math.abs(it) }
            ?: run {
                val scale = if (loadBatterySpec(scope)?.dual == true) 2 else 1
                val readings = batteryChargeReadings(home, battery, scale)
                readings.powerW?.takeIf { it.isFinite() && kotlin.math.abs(it) >= 20.0 }?.let { kotlin.math.abs(it) }
            }
            ?: records.lastOrNull { it.state == 1 && now - it.t <= 10 * 60_000L && it.w.isFinite() && kotlin.math.abs(it.w) >= 20.0 }
                ?.let { kotlin.math.abs(it.w) }

        val existingEta = activeCurrent?.get("eta") as? JsonObject
        val fallbackMinutes = existingEta?.num("minutes")
        val zlinkEta = ZLinkChargeTimeLearner.estimateEta(
            currentSoc = soc,
            currentPowerW = livePowerW,
            batteryTotalWh = totalWh,
            calibration = calibration,
            correctionEnabled = pref.enabled,
            scale = pref.scale,
            fallbackMinutes = fallbackMinutes,
            nowMs = now,
        ) ?: return base

        val oldPts: JsonArray = (activeCurrent?.get("pts") as? JsonArray) ?: JsonArray(emptyList())
        val latestPtTime = oldPts.filterIsInstance<JsonObject>().mapNotNull { it.num("t")?.toLong() }.maxOrNull() ?: 0L
        val mergedPts: JsonArray = if (oldPts.isNotEmpty() && now - latestPtTime <= 4 * 60_000L) {
            oldPts
        } else {
            val livePoint = buildJsonObject {
                put("t", now)
                soc?.let { put("soc", it) }
                livePowerW?.let { put("w", it) }
                liveBms?.voltage?.let { put("v", it) }
                liveBms?.current?.let { put("a", kotlin.math.abs(it)) }
            }
            JsonArray(oldPts + livePoint)
        }
        val spanMinutes = existingEta?.num("spanMinutes") ?: calibration.sampleMinutes.coerceAtLeast(1.0)
        val newEta = buildJsonObject {
            put("minutes", kotlin.math.round(zlinkEta.remainingMinutes * 10.0) / 10.0)
            put("at", zlinkEta.finishAtMs)
            put("ratePerHour", kotlin.math.round(zlinkEta.ratePerHour * 10.0) / 10.0)
            put("spanMinutes", kotlin.math.round(spanMinutes * 10.0) / 10.0)
            put("samples", mergedPts.size)
            put("stalled", false)
            put("source", if (zlinkEta.usedCorrection) "zlink" else "scaled")
        }
        val updatedCurrent = buildJsonObject {
            activeCurrent?.forEach { (k, v) -> if (k != "eta" && k != "pts") put(k, v) }
            if (activeCurrent == null) {
                put("id", "live-charge-$now")
                put("from", now)
                put("ended", false)
            }
            put("pts", mergedPts)
            put("eta", newEta)
        }
        return buildJsonObject {
            base.forEach { (k, v) -> if (k != "current") put(k, v) }
            put("current", updatedCurrent)
        }
    }

    private fun resolveBatteryTotalWh(scope: IosLedgerScope, liveBms: DeviceExternalSnapshot?): Double? {
        val spec = loadBatterySpec(scope)
        val specTotalWh = if (spec?.voltage != null && spec.ampHours != null) {
            spec.voltage * spec.ampHours * (if (spec.dual) 2.0 else 1.0)
        } else null
        if (specTotalWh != null && specTotalWh in 300.0..20_000.0) return specTotalWh
        val persistedBms = loadPersistedBmsProfile(scope)
        val ah = liveBms?.totalAh?.takeIf { it in 5.0..500.0 } ?: persistedBms?.totalAh ?: return null
        val cells = liveBms?.cellCount?.takeIf { it in 4..40 } ?: persistedBms?.cellCount
        val chem = liveBms?.chemistry?.ifBlank { null } ?: persistedBms?.chemistry.orEmpty()
        val nominalV = when {
            cells != null && cells in 4..40 -> cells * when (chem) {
                "磷酸铁锂" -> 3.2
                "钛酸锂" -> 2.4
                else -> 3.6
            }
            liveBms?.voltage != null && liveBms.voltage in 20.0..150.0 -> liveBms.voltage
            else -> null
        }
        return nominalV?.let { it * ah }
    }

    private fun loadChargeTimePref(scope: IosLedgerScope): ChargeTimePreferences {
        val raw = defaults.stringForKey(chargeTimeKey(scope)) ?: return ChargeTimePreferences()
        val obj = runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull() ?: return ChargeTimePreferences()
        val enabled = (obj["enabled"] as? JsonPrimitive)?.booleanOrNull ?: true
        val scale = obj.num("scale")?.takeIf { it in 0.5..2.0 } ?: 1.0
        return ChargeTimePreferences(enabled = enabled, scale = scale)
    }

    override suspend fun chargeTimeReadout(identity: AppFeatureIdentity): ChargeTimeReadout? {
        if (!repository.featureIdentityCurrent(identity)) return null
        val scope = scopeOf(identity) ?: return null
        val now = nowMillis()
        importWidgetHistory(scope, now)
        val liveBms = externalBmsSnapshot()?.takeIf {
            it.connected && !it.stale && it.lastDataAtMs > 0L && now - it.lastDataAtMs <= 15_000L
        }
        val totalWh = resolveBatteryTotalWh(scope, liveBms)
        val ledger = loadLedger(scope)
        val cal = ZLinkChargeTimeLearner.calibrate(ledger, totalWh, now)
        val pref = loadChargeTimePref(scope)
        return ChargeTimeReadout(
            identity = identity,
            preferences = pref,
            ratedKwh = totalWh?.let { kotlin.math.round((it / 1000.0) * 100.0) / 100.0 },
            calibratedSpanPct = cal.calibratedSpanPct,
            efficiencyPct = cal.efficiencyPct,
            hasCvCurve = cal.hasCvCurve,
            sampleMinutes = cal.sampleMinutes,
        )
    }

    override suspend fun saveChargeTimePreferences(identity: AppFeatureIdentity, preferences: ChargeTimePreferences): Boolean {
        if (!preferences.valid || !repository.featureIdentityCurrent(identity)) return false
        val scope = scopeOf(identity) ?: return false
        val roundedScale = kotlin.math.round(preferences.scale * 20.0) / 20.0
        val obj = buildJsonObject {
            put("enabled", preferences.enabled)
            put("scale", roundedScale.coerceIn(0.5, 2.0))
        }
        defaults.setObject(obj.toString(), forKey = chargeTimeKey(scope))
        defaults.synchronize()
        onRangePreferenceChanged?.invoke()
        return true
    }

    /** Record a fresh vehicle observation into the local iOS ledger (foreground and background refreshes). */
    public fun recordObservation(state: AppState) {
        val pair = scopeOf(state) ?: return
        val identity = pair.first
        val scope = pair.second
        if (!repository.featureIdentityCurrent(identity)) return
        val now = nowMillis()
        importWidgetHistory(scope, now)
        val value = observation(state) ?: return
        saveTelemetry(scope, value, now)
        val record = BatteryRecord(
            t = value.timeMs, v = value.voltage ?: Double.NaN, a = value.currentA ?: Double.NaN,
            w = power(value.voltage, value.currentA), soc = value.soc ?: -1,
            temp = value.temperatureC ?: -128, state = value.charging, powered = value.powered,
            odo = value.odo, chargedMin = value.chargedMin,
        )
        recordChargeState(scope, value.charging, value.timeMs, now)
        if (!record.valid(now)) return
        val rows = loadLedger(scope)
        val previous = rows.lastOrNull()
        if (previous != null && value.timeMs <= previous.t) return
        if (previous != null && !wanted(previous, record)) return
        saveLedger(scope, trim(rows + record, now))
    }

    private fun wanted(previous: BatteryRecord, next: BatteryRecord): Boolean = BatteryHistory.wanted(previous, next)

    private fun power(voltage: Double?, current: Double?): Double =
        if (voltage != null && current != null && voltage.isFinite() && current.isFinite())
            kotlin.math.round(voltage * current * 10.0) / 10.0 else Double.NaN

    private fun trim(rows: List<BatteryRecord>, now: Long): List<BatteryRecord> =
        rows.filter { it.t >= now - LEDGER_RETENTION_MS }.sortedBy { it.t }.distinctBy { it.t }.takeLast(MAX_RECORDS)

    private fun loadLedger(scope: IosLedgerScope): List<BatteryRecord> {
        val raw = defaults.stringForKey(ledgerKey(scope)) ?: return emptyList()
        val arr = runCatching { json.parseToJsonElement(raw) as? JsonArray }.getOrNull() ?: return emptyList()
        return arr.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val t = (obj["t"] as? JsonPrimitive)?.longOrNull ?: return@mapNotNull null
            val record = BatteryRecord(
                t = t, v = obj.num("v") ?: Double.NaN, a = obj.num("a") ?: Double.NaN, w = obj.num("w") ?: Double.NaN,
                soc = (obj["soc"] as? JsonPrimitive)?.doubleOrNull?.toInt() ?: -1,
                temp = (obj["temp"] as? JsonPrimitive)?.doubleOrNull?.toInt() ?: -128,
                state = (obj["chg"] as? JsonPrimitive)?.doubleOrNull?.toInt() ?: -1,
                powered = (obj["pwr"] as? JsonPrimitive)?.doubleOrNull?.toInt() ?: -1,
                odo = (obj["odo"] as? JsonPrimitive)?.doubleOrNull?.toInt() ?: -1, chargedMin = -1,
            )
            record
        }.sortedBy { it.t }
    }

    private fun saveLedger(scope: IosLedgerScope, rows: List<BatteryRecord>) {
        val arr = buildJsonArray {
            rows.forEach { r ->
                add(buildJsonObject {
                    put("t", r.t)
                    if (r.v.isFinite()) put("v", r.v)
                    if (r.a.isFinite()) put("a", r.a)
                    if (r.w.isFinite()) put("w", r.w)
                    if (r.soc in 0..100) put("soc", r.soc)
                    if (r.temp != -128) put("temp", r.temp)
                    if (r.state >= 0) put("chg", r.state)
                    if (r.powered >= 0) put("pwr", r.powered)
                    if (r.odo >= 0) put("odo", r.odo)
                })
            }
        }
        defaults.setObject(arr.toString(), forKey = ledgerKey(scope))
        defaults.synchronize()
    }

    private data class LegacySample(
        val timeMs: Long, val soc: Double?, val charging: Boolean?, val voltage: Double?, val currentA: Double?, val temperatureC: Double?,
    )

    private fun loadLegacySamples(vin: String): List<LegacySample> {
        val raw = defaults.stringForKey(samplesKey(vin)) ?: return emptyList()
        val arr = runCatching { json.parseToJsonElement(raw) as? JsonArray }.getOrNull() ?: return emptyList()
        return arr.mapNotNull { el ->
            val obj = el as? JsonObject ?: return@mapNotNull null
            val t = (obj["t"] as? JsonPrimitive)?.longOrNull ?: return@mapNotNull null
            LegacySample(t, (obj["soc"] as? JsonPrimitive)?.doubleOrNull, (obj["chg"] as? JsonPrimitive)?.booleanOrNull,
                (obj["v"] as? JsonPrimitive)?.doubleOrNull, (obj["a"] as? JsonPrimitive)?.doubleOrNull,
                (obj["temp"] as? JsonPrimitive)?.doubleOrNull)
        }.sortedBy { it.timeMs }
    }

    private fun loadBatterySpec(scope: IosLedgerScope): HistoryBatterySpec? {
        val raw = defaults.stringForKey(specKey(scope)) ?: defaults.stringForKey(legacySpecKey(scope.vin)) ?: return null
        val obj = runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull() ?: return null
        return HistoryBatterySpec(
            voltage = obj.num("v"), ampHours = obj.num("ah"),
            series = (obj["cells"] as? JsonPrimitive)?.doubleOrNull?.toInt(),
            dual = (obj["dual"] as? JsonPrimitive)?.booleanOrNull ?: false,
        ).takeIf { it.valid }
    }

    override suspend fun saveBatterySpec(identity: AppFeatureIdentity, spec: HistoryBatterySpec): Boolean {
        if (!spec.valid || !repository.featureIdentityCurrent(identity)) return false
        val scope = scopeOf(identity) ?: return false
        val obj = buildJsonObject {
            spec.voltage?.let { put("v", it) }
            spec.ampHours?.let { put("ah", it) }
            spec.series?.let { put("cells", it) }
            put("dual", spec.dual)
        }
        defaults.setObject(obj.toString(), forKey = specKey(scope))
        defaults.synchronize()
        onRangePreferenceChanged?.invoke()
        return true
    }

    private data class PersistedBmsProfile(
        val soh: Int? = null,
        val totalAh: Double? = null,
        val cycleCount: Int? = null,
        val cellCount: Int? = null,
        val chemistry: String = "",
    )

    private fun loadPersistedBmsProfile(scope: IosLedgerScope): PersistedBmsProfile? {
        val raw = defaults.stringForKey(bmsProfileKey(scope)) ?: return null
        val obj = runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull() ?: return null
        return PersistedBmsProfile(
            soh = (obj["soh"] as? JsonPrimitive)?.doubleOrNull?.toInt()?.takeIf { it in 1..100 },
            totalAh = obj.num("totalAh")?.takeIf { it in 5.0..500.0 },
            cycleCount = (obj["cycles"] as? JsonPrimitive)?.doubleOrNull?.toInt()?.takeIf { it in 0..20_000 },
            cellCount = (obj["cells"] as? JsonPrimitive)?.doubleOrNull?.toInt()?.takeIf { it in 1..40 },
            chemistry = obj.text("chemistry"),
        )
    }

    /** 连接上蓝牙保护板并读出真实电池参数后，直接覆写并持久化电池设置（标称电压/总容量/串数）与 BMS 档案。 */
    private fun syncBatterySpecFromBms(scope: IosLedgerScope, bms: DeviceExternalSnapshot) {
        val cells = bms.cellCount?.takeIf { it in 1..40 }
        val totalAh = bms.totalAh?.takeIf { it.isFinite() && it in 5.0..500.0 }
            ?.let { kotlin.math.round(it * 10.0) / 10.0 }
        val nominalV = when {
            cells != null -> {
                val perCell = when (bms.chemistry) {
                    "磷酸铁锂" -> 3.2
                    "钛酸锂" -> 2.4
                    else -> 3.6
                }
                kotlin.math.round(cells * perCell * 10.0) / 10.0
            }
            bms.voltage != null && bms.voltage in 12.0..150.0 ->
                kotlin.math.round(bms.voltage).toDouble()
            else -> null
        }

        // 1) 直接覆写并持久化电池设置（specKey），使「电池设置」弹窗与后续估算续航永久保持板卡真实参数
        if (cells != null || (nominalV != null && totalAh != null)) {
            val current = loadBatterySpec(scope)
            val nextVoltage = if (totalAh != null) nominalV ?: current?.voltage else current?.voltage
            val nextAh = if (nextVoltage != null) totalAh ?: current?.ampHours else current?.ampHours
            val nextCells = cells ?: current?.series
            val nextDual = current?.dual ?: false
            val candidate = HistoryBatterySpec(
                voltage = nextVoltage,
                ampHours = nextAh,
                series = nextCells,
                dual = nextDual,
            )
            if (candidate.valid && candidate != current) {
                val obj = buildJsonObject {
                    candidate.voltage?.let { put("v", it) }
                    candidate.ampHours?.let { put("ah", it) }
                    candidate.series?.let { put("cells", it) }
                    put("dual", candidate.dual)
                }
                defaults.setObject(obj.toString(), forKey = specKey(scope))
                defaults.synchronize()
                onRangePreferenceChanged?.invoke()
                IosAppLog.event(
                    "ant-bms",
                    "电池设置同步",
                    "已覆盖并持久化电池设置 v=${candidate.voltage}V ah=${candidate.ampHours}Ah cells=${candidate.series}S",
                )
            }
        }

        // 2) 持久化 BMS 硬件健康度/容量/循环档案，断开蓝牙后电池详情页依然可读到真实档案
        if (bms.soh != null || totalAh != null || bms.cycleCount != null || cells != null) {
            val prev = loadPersistedBmsProfile(scope)
            val nextSoh = bms.soh ?: prev?.soh
            val nextTotalAh = totalAh ?: prev?.totalAh
            val nextCycles = bms.cycleCount ?: prev?.cycleCount
            val nextCells = cells ?: prev?.cellCount
            val nextChem = bms.chemistry.ifBlank { prev?.chemistry.orEmpty() }
            val next = PersistedBmsProfile(nextSoh, nextTotalAh, nextCycles, nextCells, nextChem)
            if (next != prev) {
                val obj = buildJsonObject {
                    next.soh?.let { put("soh", it) }
                    next.totalAh?.let { put("totalAh", it) }
                    next.cycleCount?.let { put("cycles", it) }
                    next.cellCount?.let { put("cells", it) }
                    if (next.chemistry.isNotBlank()) put("chemistry", next.chemistry)
                }
                defaults.setObject(obj.toString(), forKey = bmsProfileKey(scope))
                defaults.synchronize()
            }
        }
    }

    /**
     * 将外接蓝牙保护板（如蚂蚁 ANT~BLE24EKCB-3A8L）的实时高精读数（电压/电流/功率/SOC/充放电态）
     * 节流并入本地电池台账，同时将真实电池规格自动覆盖并持久化至电池设置。
     */
    public fun recordBmsObservation(state: AppState, bms: DeviceExternalSnapshot) {
        if (!bms.connected || bms.stale) return
        val identity = state.historyIdentity() ?: return
        val scope = scopeOf(identity) ?: return
        val now = nowMillis()
        if (bms.lastDataAtMs <= 0L || now - bms.lastDataAtMs > 15_000L) return
        syncBatterySpecFromBms(scope, bms)
        val voltage = bms.voltage?.takeIf { it.isFinite() && it in 1.0..160.0 } ?: return
        val current = bms.current?.takeIf { it.isFinite() && it in -500.0..500.0 } ?: return
        val power = bms.power?.takeIf { it.isFinite() } ?: (voltage * current)
        val home = state.responses["vehicle_home"]?.takeIf { it.ok }?.obj()
        val soc = bms.soc?.takeIf { it in 0..100 } ?: state.status?.soc?.let { kotlin.math.round(it).toInt() }?.takeIf { it in 0..100 } ?: return
        // 节流：每 30 秒写一条，或 SOC 发生变动时立即记录并通知灵动岛/小组件同步最新软件估算续航
        val socChanged = lastBmsLedgerSoc != null && lastBmsLedgerSoc != soc
        if (now - lastBmsLedgerAtMs < 30_000L && lastBmsLedgerSoc == soc) return
        lastBmsLedgerAtMs = now
        lastBmsLedgerSoc = soc
        if (socChanged) onRangePreferenceChanged?.invoke()
        val mileageKm = home?.num("totalRideMile", "totalMileage", "mileage") ?: state.status?.mileageKm
        val odo = mileageKm?.takeIf { it >= 0.0 && it <= Int.MAX_VALUE / 1000.0 }
            ?.let { kotlin.math.round(it * 1000.0).toInt() } ?: -1
        val chargeState = when (bms.chargeState) {
            "CHARGING" -> 1
            "DISCHARGING" -> 0
            "IDLE" -> 0
            else -> if (current < -0.5) 1 else 0
        }
        val record = BatteryRecord(
            t = now,
            v = voltage,
            a = kotlin.math.abs(current),
            w = kotlin.math.abs(power),
            soc = soc,
            temp = bms.temperature?.takeIf { it.isFinite() && it in -50.0..150.0 }?.let { kotlin.math.round(it).toInt() } ?: -128,
            state = chargeState,
            powered = if (chargeState == 1 || kotlin.math.abs(current) >= 0.5) 1 else 0,
            odo = odo,
            chargedMin = -1,
        )
        val ledger = loadLedger(scope).toMutableList()
        if (ledger.lastOrNull()?.t == now) ledger[ledger.lastIndex] = record else ledger += record
        val trimmed = ledger.filter { it.t >= now - LEDGER_RETENTION_MS }.takeLast(MAX_RECORDS)
        saveLedger(scope, trimmed)
    }

    override suspend fun batteryRange(identity: AppFeatureIdentity): BatteryRangeReadout? {
        if (!repository.featureIdentityCurrent(identity)) return null
        val scope = scopeOf(identity) ?: return null
        val now = nowMillis()
        importWidgetHistory(scope, now)
        val pref = loadRangePref(scope)
        val st = repository.state.value
        val home = st.responses["vehicle_home"]?.takeIf { it.ok }?.obj()
        val liveBms = externalBmsSnapshot()?.takeIf {
            it.connected && !it.stale && it.lastDataAtMs > 0L && now - it.lastDataAtMs <= 15_000L
        }
        val soc = liveBms?.soc?.toDouble() ?: st.status?.soc
        val reportedRemaining = home?.num("hmiRidableMile", "remainingMileage", "range", "rangeKm")
        val currentOdoKm = home?.num("totalRideMile", "totalMileage", "mileage") ?: st.status?.mileageKm
        val isCharging = when (liveBms?.chargeState) {
            "CHARGING" -> true
            "DISCHARGING" -> false
            else -> (chargingOf(home) == 1)
        }
        val spec = loadBatterySpec(scope)
        val specTotalWh = if (spec?.voltage != null && spec.ampHours != null) {
            spec.voltage * spec.ampHours * (if (spec.dual) 2.0 else 1.0)
        } else null
        val persistedBms = loadPersistedBmsProfile(scope)
        // 若未手填电池铭牌，则优先用蚂蚁 BMS 实时或已持久化的物理容量 Ah 与串数推算真实总能量 Wh
        val bmsTotalWh = run {
            val ah = liveBms?.totalAh?.takeIf { it in 5.0..500.0 } ?: persistedBms?.totalAh
            if (ah != null && ah in 5.0..500.0) {
                val cells = liveBms?.cellCount?.takeIf { it in 4..40 } ?: persistedBms?.cellCount
                val chem = liveBms?.chemistry?.ifBlank { null } ?: persistedBms?.chemistry.orEmpty()
                val nominalV = when {
                    cells != null && cells in 4..40 -> cells * when (chem) {
                        "磷酸铁锂" -> 3.2
                        "钛酸锂" -> 2.4
                        else -> 3.6
                    }
                    liveBms?.voltage != null && liveBms.voltage in 20.0..150.0 -> liveBms.voltage
                    else -> null
                }
                nominalV?.let { it * ah }
            } else null
        }
        val totalWh = specTotalWh ?: bmsTotalWh

        val ledger = loadLedger(scope)
        val zlink = ZLinkRangeLearner.estimate(
            records = ledger,
            currentSoc = soc,
            currentOdometerKm = currentOdoKm,
            isCharging = isCharging,
            apiReportedRangeKm = reportedRemaining,
            batteryTotalWh = totalWh,
            nowMs = now,
        )

        val effectiveFullKm = when (pref.mode) {
            "custom" -> pref.fullKm
            "estimated" -> zlink.fullKm
            else -> null
        }
        syncWidgetRangePref(scope, pref.mode, effectiveFullKm)

        return when (pref.mode) {
            "estimated" -> BatteryRangeReadout(
                identity = identity,
                preferences = pref,
                basis = zlink.basis,
                reason = zlink.reason,
                remainingKm = zlink.remainingKm,
                daysSinceCharge = zlink.daysSinceCharge,
                drivenKm = zlink.drivenKmSinceCharge,
                usedPercent = zlink.usedSocSinceCharge,
                kmPerTenPercent = zlink.kmPerTenPercent,
                lowReserve = zlink.lowReserve,
                depleted = zlink.depleted,
                fullKm = zlink.fullKm,
                learnedSegments = zlink.segmentCount,
                learnedSocDrop = zlink.totalLearnedSocDrop,
                learningTargetSocDrop = 60.0,
                standbyRatePctPerDay = zlink.standbyRatePctPerDay,
            )
            "custom" -> {
                val customRemaining = if (soc != null && pref.fullKm != null) {
                    val usable = ZLinkRangeLearner.usableSoc(soc)
                    kotlin.math.floor((usable / 100.0) * pref.fullKm * 10.0 + 0.5) / 10.0
                } else reportedRemaining
                BatteryRangeReadout(
                    identity = identity,
                    preferences = pref,
                    basis = "custom",
                    remainingKm = customRemaining,
                    daysSinceCharge = zlink.daysSinceCharge,
                    drivenKm = zlink.drivenKmSinceCharge,
                    usedPercent = zlink.usedSocSinceCharge,
                    kmPerTenPercent = pref.fullKm?.let { kotlin.math.floor(it + 0.5) / 10.0 },
                    lowReserve = zlink.lowReserve,
                    depleted = zlink.depleted,
                    fullKm = pref.fullKm,
                    learnedSegments = zlink.segmentCount,
                    learnedSocDrop = zlink.totalLearnedSocDrop,
                    learningTargetSocDrop = 60.0,
                    standbyRatePctPerDay = zlink.standbyRatePctPerDay,
                )
            }
            else -> BatteryRangeReadout(
                identity = identity,
                preferences = pref,
                basis = "default",
                remainingKm = reportedRemaining,
                daysSinceCharge = zlink.daysSinceCharge,
                drivenKm = zlink.drivenKmSinceCharge,
                usedPercent = zlink.usedSocSinceCharge,
                kmPerTenPercent = zlink.kmPerTenPercent,
                fullKm = zlink.fullKm,
                learnedSegments = zlink.segmentCount,
                learnedSocDrop = zlink.totalLearnedSocDrop,
                learningTargetSocDrop = 60.0,
                standbyRatePctPerDay = zlink.standbyRatePctPerDay,
            )
        }
    }

    /** 将主页面的「续航来源」偏好与满电基准同步给 App Group，供灵动岛与桌面小组件后台独立刷新保持一致。 */
    private fun syncWidgetRangePref(scope: IosLedgerScope, mode: String, fullKm: Double?) {
        val groupDefaults = widgetAppGroupIdentifier?.let { NSUserDefaults(suiteName = it) } ?: return
        val obj = buildJsonObject {
            put("vin", normVin(scope.vin))
            put("mode", mode)
            fullKm?.takeIf { it.isFinite() && it in 10.0..2000.0 }?.let { put("fullKm", it) }
        }
        groupDefaults.setObject(obj.toString(), forKey = "zeehocoui.ios.widget-range-pref.v1")
        groupDefaults.synchronize()
    }

    /** 供灵动岛与桌面小组件前台快照同步调用：当用户开启软件估算/自定义续航时，返回与首页一致的续航里程。 */
    public suspend fun preferredSurfaceRangeKm(state: AppState): Double? {
        val identity = state.historyIdentity() ?: return null
        val readout = batteryRange(identity) ?: return null
        return when (readout.preferences.mode) {
            "estimated", "custom" -> readout.remainingKm?.takeIf { it.isFinite() && it in 0.0..2000.0 }
            else -> null
        }
    }

    private fun JsonObject.num(vararg keys: String): Double? {
        for (key in keys) (this[key] as? JsonPrimitive)?.doubleOrNull?.takeIf { it.isFinite() }?.let { return it }
        return null
    }

    override suspend fun saveBatteryRange(identity: AppFeatureIdentity, preferences: BatteryRangePreferences): Boolean {
        if (!preferences.valid || !repository.featureIdentityCurrent(identity)) return false
        val scope = scopeOf(identity) ?: return false
        val obj = buildJsonObject {
            put("mode", preferences.mode)
            preferences.fullKm?.let { put("fullKm", it) }
        }
        defaults.setObject(obj.toString(), forKey = rangeKey(scope))
        defaults.synchronize()
        syncWidgetRangePref(scope, preferences.mode, preferences.fullKm)
        onRangePreferenceChanged?.invoke()
        return true
    }

    private fun loadRangePref(scope: IosLedgerScope): BatteryRangePreferences {
        val raw = defaults.stringForKey(rangeKey(scope)) ?: defaults.stringForKey(legacyRangeKey(scope.vin)) ?: return BatteryRangePreferences()
        val obj = runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull() ?: return BatteryRangePreferences()
        return BatteryRangePreferences(
            mode = (obj["mode"] as? JsonPrimitive)?.contentOrNull ?: "default",
            fullKm = obj.num("fullKm"),
        ).takeIf { it.valid } ?: BatteryRangePreferences()
    }

    override suspend fun read(request: HistoryReadRequest): HistoryHostReadout? {
        if (!repository.featureIdentityCurrent(request.identity)) return null
        val scope = scopeOf(request.identity)
        val now = nowMillis()
        scope?.let { importWidgetHistory(it, now) }
        val ledger = scope?.let { loadLedger(it) }.orEmpty()
        val records = if (ledger.isNotEmpty()) ledger else
            scope?.let { loadLegacyRecords(it.vin) }.orEmpty()
        val from = request.fromMs ?: (now - windowMs(request.range))
        val to = request.toMs ?: now
        val telemetry = scope?.let { loadTelemetry(it) }.orEmpty()
        val samples = (records.filter { it.t in from..to }.map { record ->
            AppHistorySample(
                accountId = request.identity.accountId, ownerAccountId = request.identity.ownerAccountId,
                vin = request.identity.vin, timeMs = record.t,
                voltage = record.v.takeIf { it.isFinite() },
                temperatureC = record.temp.takeIf { it != -128 }?.toDouble(),
                soc = record.soc.takeIf { it in 0..100 }?.toDouble(),
            )
        } + telemetry.filter { it.timeMs in from..to }.map { row ->
            AppHistorySample(request.identity.accountId, request.identity.ownerAccountId, request.identity.vin,
                row.timeMs, row.voltage, row.temperatureC, row.soc)
        }).groupBy { it.timeMs }.map { (_, rows) ->
            rows.reduce { older, newer -> older.copy(
                voltage = newer.voltage ?: older.voltage,
                temperatureC = newer.temperatureC ?: older.temperatureC,
                soc = newer.soc ?: older.soc,
            ) }
        }.sortedBy { it.timeMs }
        val spec = scope?.let(::loadBatterySpec)
        val persistedBms = scope?.let(::loadPersistedBmsProfile)
        val analysis = if (request.includeAnalysis) analyze(records, spec, persistedBms, request.range, now) else BatteryAnalysis()
        val charge = if (request.includeAnalysis) scope?.let { chargeHistory(it, records, now) } else null
        val breaks = records.filter { it.state == 1 }.map { it.t }.toSet()
        return HistoryHostReadout(
            request.identity,
            samples,
            analysis,
            chargeHistory = charge,
            localAnalysisAvailable = records.isNotEmpty() || telemetry.isNotEmpty() || spec != null || persistedBms != null,
            socBreaks = breaks,
        )
    }

    private fun loadLegacyRecords(vin: String): List<BatteryRecord> =
        loadLegacySamples(vin).map { row ->
            BatteryRecord(
                t = row.timeMs, v = row.voltage ?: Double.NaN, a = row.currentA ?: Double.NaN,
                w = power(row.voltage, row.currentA), soc = row.soc?.let { kotlin.math.round(it).toInt() } ?: -1,
                temp = row.temperatureC?.let { kotlin.math.round(it).toInt() } ?: -128,
                state = if (row.charging == true) 1 else if (row.charging == false) 0 else -1,
                powered = -1, odo = -1, chargedMin = -1,
            )
        }

    private fun windowMs(range: String): Long = when (range) {
        "3d" -> 3L * 86_400_000L
        "7d" -> 7L * 86_400_000L
        "30d" -> 31L * 86_400_000L
        else -> 86_400_000L
    }

    private fun analyze(
        all: List<BatteryRecord>,
        spec: HistoryBatterySpec?,
        persistedBms: PersistedBmsProfile?,
        range: String,
        now: Long,
    ): BatteryAnalysis {
        val report = BatteryHistory.buildReport(all, range, now)
        val normalized = BatteryHistory.normalizeRange(range)
        val from = maxOf(now - when (normalized) {
            "3d" -> 3L * 86_400_000L
            "7d" -> 7L * 86_400_000L
            "30d" -> 31L * 86_400_000L
            else -> 86_400_000L
        }, now - BatteryHistory.RETENTION_MS)
        val inRange = all.filter { it.valid(now) && it.t >= from }
        val estimates = mutableListOf<Double>()
        var segStart: Int? = null
        var segAh = 0.0
        var previous: BatteryRecord? = null
        fun flush(endSoc: Int?) {
            val start = segStart
            if (start != null && endSoc != null && endSoc - start >= 20 && segAh > 0.5) {
                val est = segAh / ((endSoc - start) / 100.0)
                if (est in 5.0..500.0) estimates += est
            }
            segStart = null
            segAh = 0.0
        }
        for (record in inRange) {
            val prior = previous
            if (record.state == 1 && record.soc in 0..100) {
                val dt = prior?.let { record.t - it.t } ?: 0L
                if (segStart == null || prior == null || prior.state != 1 || dt !in 1..900_000L) {
                    flush(prior?.soc); segStart = record.soc; segAh = 0.0
                } else {
                    val currents = listOf(prior.a, record.a).filter { it.isFinite() && it in 0.5..200.0 }
                    if (currents.isNotEmpty()) segAh += (currents.sum() / currents.size) * (dt / 3_600_000.0)
                }
            } else flush(prior?.soc)
            previous = record
        }
        flush(previous?.soc)

        val estimatedAh = estimates.takeIf { it.isNotEmpty() }?.sorted()?.let { it[it.size / 2] }
        // 若已从蓝牙保护板读取并持久化了真实总容量 / 健康度，优先使用板卡真实值；否则回退充电台账估算
        val capacityAh = persistedBms?.totalAh ?: estimatedAh
        val rated = spec?.ampHours?.takeIf { it > 0 }
        val health = when {
            persistedBms?.soh != null -> buildJsonObject {
                put("classification", "estimate")
                put("reason", "bms")
                put("percent", persistedBms.soh.toDouble().coerceIn(10.0, 100.0))
            }
            estimatedAh != null && rated != null -> buildJsonObject {
                put("classification", "estimate")
                put("reason", "estimate")
                put("percent", ((estimatedAh / rated) * 100.0).coerceIn(10.0, 120.0))
            }
            estimatedAh != null -> buildJsonObject {
                put("classification", "reference")
                put("reason", "no-spec")
            }
            else -> null
        }

        // 无论是否存在完整充电估算分段，都必须回填持久化电池设置（nominal 与 scale），确保「电池设置」始终回显真实规格
        val nominalObj = when {
            spec != null -> buildJsonObject {
                spec.voltage?.let { put("v", it) }
                spec.ampHours?.let { put("ah", it) }
                spec.series?.let { put("series", it) }
                put("dual", spec.dual)
            }
            persistedBms != null && (persistedBms.cellCount != null || persistedBms.totalAh != null) -> buildJsonObject {
                persistedBms.cellCount?.let { cells ->
                    val perCell = when (persistedBms.chemistry) {
                        "磷酸铁锂" -> 3.2
                        "钛酸锂" -> 2.4
                        else -> 3.6
                    }
                    put("v", kotlin.math.round(cells * perCell * 10.0) / 10.0)
                    put("series", cells)
                }
                persistedBms.totalAh?.let { put("ah", it) }
                put("dual", false)
            }
            else -> null
        }

        val payload = buildJsonObject {
            put("history", report)
            put("scale", if (spec?.dual == true) 2 else 1)
            capacityAh?.let { put("capacity", buildJsonObject { put("ah", it) }) }
            health?.let { put("health", it) }
            nominalObj?.let { put("nominal", it) }
        }
        return BatteryAnalysis.fromJson(payload)
    }

    override fun navigate(identity: AppFeatureIdentity, latitude: Double, longitude: Double, address: String): Boolean =
        navigate(identity, latitude, longitude, address, HistoryMapNavigationProvider.Apple)

    override fun availableNavigationProviders(): List<HistoryMapNavigationProvider> {
        val app = UIApplication.sharedApplication
        fun installed(scheme: String): Boolean {
            val url = NSURL.URLWithString(scheme) ?: return false
            return app.canOpenURL(url)
        }
        return buildList {
            add(HistoryMapNavigationProvider.Apple)
            if (installed("iosamap://")) add(HistoryMapNavigationProvider.Amap)
            if (installed("baidumap://")) add(HistoryMapNavigationProvider.Baidu)
            if (installed("qqmap://")) add(HistoryMapNavigationProvider.Tencent)
            if (installed("comgooglemaps://")) add(HistoryMapNavigationProvider.Google)
        }
    }

    override fun navigate(
        identity: AppFeatureIdentity,
        latitude: Double,
        longitude: Double,
        address: String,
        provider: HistoryMapNavigationProvider,
        visit: ParkingMapVisit?,
    ): Boolean {
        if (!repository.featureIdentityCurrent(identity) || !repository.state.value.parkingVisible(identity, visit)) return false
        if (!latitude.isFinite() || !longitude.isFinite() ||
            latitude !in -85.05112878..85.05112878 || longitude !in -180.0..180.0 ||
            (latitude == 0.0 && longitude == 0.0)) return false
        val label = address.ifBlank { "Vehicle" }
        val encoded = (label as NSString).stringByAddingPercentEncodingWithAllowedCharacters(
            NSCharacterSet.URLQueryAllowedCharacterSet
        ) ?: "Vehicle"
        val (wgsLat, wgsLon) = gcj02ToWgs84(latitude, longitude)
        val candidates = when (provider) {
            HistoryMapNavigationProvider.Apple -> listOf(
                "maps://?daddr=$wgsLat,$wgsLon&q=$encoded&dirflg=d",
                "https://maps.apple.com/?daddr=$wgsLat,$wgsLon&q=$encoded&dirflg=d",
            )
            HistoryMapNavigationProvider.Amap -> listOf(
                "iosamap://navi?sourceApplication=ZeehoCoui&poiname=$encoded&lat=$latitude&lon=$longitude&dev=0&style=2",
            )
            HistoryMapNavigationProvider.Baidu -> listOf(
                "baidumap://map/direction?destination=latlng:$latitude,$longitude|name:$encoded&coord_type=gcj02&mode=driving&src=ios.zeeho.coui",
            )
            HistoryMapNavigationProvider.Tencent -> listOf(
                "qqmap://map/routeplan?type=drive&to=$encoded&tocoord=$latitude,$longitude&referer=ZeehoCoui",
            )
            HistoryMapNavigationProvider.Google -> listOf(
                "comgooglemaps://?daddr=$wgsLat,$wgsLon&directionsmode=driving",
            )
        }
        val app = UIApplication.sharedApplication
        for (rawUrl in candidates) {
            val url = NSURL.URLWithString(rawUrl) ?: continue
            if (app.canOpenURL(url)) {
                app.openURL(url, options = emptyMap<Any?, Any?>(), completionHandler = null)
                return true
            }
        }
        if (provider == HistoryMapNavigationProvider.Apple) {
            val appleUrl = NSURL.URLWithString("https://maps.apple.com/?daddr=$wgsLat,$wgsLon&q=$encoded&dirflg=d") ?: return false
            app.openURL(appleUrl, options = emptyMap<Any?, Any?>(), completionHandler = null)
            return true
        }
        return false
    }

    override fun supportedMapProviders(): List<String> = listOf("apple")

    @Composable
    override fun mapProvider(): String = "apple"

    override suspend fun saveMapProvider(provider: String): Boolean =
        provider.trim().lowercase() == "apple"

    override suspend fun locateDevice(): HistoryMapPoint? {
        val holder = IosMapHolder()
        try {
            return withTimeoutOrNull(12_000) {
                suspendCancellableCoroutine { cont ->
                    holder.startLocationUpdates { state ->
                        if (cont.isActive && (state.point != null || state.error != null)) {
                            holder.stopLocationUpdates()
                            cont.resume(state.point)
                        }
                    }
                }
            }
        } finally {
            holder.dispose()
        }
    }

    override fun openLocationSettings(): Boolean {
        val url = NSURL.URLWithString(UIApplicationOpenSettingsURLString) ?: return false
        UIApplication.sharedApplication.openURL(url, options = emptyMap<Any?, Any?>(), completionHandler = null)
        return true
    }

    override suspend fun address(identity: AppFeatureIdentity, latitude: Double, longitude: Double, visit: ParkingMapVisit?): String? {
        if (!repository.featureIdentityCurrent(identity) || !repository.state.value.parkingVisible(identity, visit)) return null
        if (!latitude.isFinite() || !longitude.isFinite() ||
            latitude !in -85.05112878..85.05112878 || longitude !in -180.0..180.0 ||
            (latitude == 0.0 && longitude == 0.0)) return null
        val (wgsLat, wgsLon) = gcj02ToWgs84(latitude, longitude)
        return suspendCancellableCoroutine { cont ->
            val geocoder = CLGeocoder()
            cont.invokeOnCancellation { geocoder.cancelGeocode() }
            val loc = CLLocation(latitude = wgsLat, longitude = wgsLon)
            geocoder.reverseGeocodeLocation(loc) { placemarks, _ ->
                if (!cont.isActive) return@reverseGeocodeLocation
                if (!repository.featureIdentityCurrent(identity) || !repository.state.value.parkingVisible(identity, visit)) {
                    cont.resume(null)
                    return@reverseGeocodeLocation
                }
                val mark = placemarks?.firstOrNull() as? CLPlacemark
                val formatted = mark?.let { pm ->
                    listOfNotNull(
                        pm.administrativeArea,
                        pm.locality?.takeIf { it != pm.administrativeArea },
                        pm.subLocality,
                        pm.thoroughfare,
                        pm.subThoroughfare,
                        pm.name?.takeIf { it != pm.thoroughfare && it != pm.subLocality },
                    ).distinct().joinToString("").trim().take(512).takeIf { it.isNotBlank() }
                }
                cont.resume(formatted)
            }
        }
    }

    // --- iOS 原生 MapKit 投屏导航：城市解析 / 附近 POI / 地点搜索 / 路线规划 / 设备罗盘 ---

    private fun validCoord(lat: Double, lon: Double): Boolean =
        lat.isFinite() && lon.isFinite() && lat in -85.05112878..85.05112878 && lon in -180.0..180.0 && !(lat == 0.0 && lon == 0.0)

    private fun mapItemToPlace(item: MKMapItem, index: Int): ProjectionNavPlace? {
        val placemark = item.placemark
        var gcjLat = 0.0
        var gcjLon = 0.0
        placemark.coordinate.useContents {
            gcjLat = latitude
            gcjLon = longitude
        }
        if (!validCoord(gcjLat, gcjLon)) return null
        val name = item.name?.trim().orEmpty().ifBlank { placemark.name?.trim().orEmpty() }
        if (name.isBlank()) return null
        val district = placemark.subLocality?.trim().orEmpty()
            .ifBlank { placemark.locality?.trim().orEmpty() }
            .ifBlank { placemark.administrativeArea?.trim().orEmpty() }
        val addr = listOfNotNull(
            placemark.locality?.takeIf { it != district },
            placemark.subLocality,
            placemark.thoroughfare,
            placemark.subThoroughfare,
        ).distinct().joinToString("").trim().ifBlank { placemark.title?.trim().orEmpty() }
        return ProjectionNavPlace(
            id = "mk_${index}_${(gcjLat * 1e5).roundToInt()}_${(gcjLon * 1e5).roundToInt()}",
            name = name.take(120),
            district = district.take(80),
            address = addr.take(200),
            point = HistoryMapPoint(gcjLat, gcjLon),
        )
    }

    override suspend fun projectionCity(identity: AppFeatureIdentity, point: HistoryMapPoint): ProjectionNavCity? {
        if (!repository.featureIdentityCurrent(identity) || !validCoord(point.latitude, point.longitude)) return null
        val (wgsLat, wgsLon) = gcj02ToWgs84(point.latitude, point.longitude)
        return withTimeoutOrNull(10_000L) {
            suspendCancellableCoroutine { cont ->
                val geocoder = CLGeocoder()
                cont.invokeOnCancellation { geocoder.cancelGeocode() }
                geocoder.reverseGeocodeLocation(CLLocation(latitude = wgsLat, longitude = wgsLon)) { placemarks, _ ->
                    if (!cont.isActive) return@reverseGeocodeLocation
                    if (!repository.featureIdentityCurrent(identity)) {
                        cont.resume(null); return@reverseGeocodeLocation
                    }
                    val pm = placemarks?.firstOrNull() as? CLPlacemark
                    val name = pm?.locality?.trim()?.takeIf { it.isNotBlank() }
                        ?: pm?.administrativeArea?.trim()?.takeIf { it.isNotBlank() }
                        ?: pm?.subAdministrativeArea?.trim()?.takeIf { it.isNotBlank() }
                    val code = pm?.postalCode?.trim().orEmpty().ifBlank { pm?.ISOcountryCode?.trim().orEmpty() }
                    cont.resume(name?.let { ProjectionNavCity(name = it, code = code, adcode = code) })
                }
            }
        }
    }

    override suspend fun nearbyProjectionPlaces(identity: AppFeatureIdentity, point: HistoryMapPoint): List<ProjectionNavPlace>? {
        if (!repository.featureIdentityCurrent(identity) || !validCoord(point.latitude, point.longitude)) return null
        return withTimeoutOrNull(10_000L) {
            suspendCancellableCoroutine { cont ->
                val req = MKLocalSearchRequest().apply {
                    naturalLanguageQuery = "充电站"
                    // MapKit 区域坐标在中国大陆使用 GCJ-02，与 MKMapView 保持一致
                    region = MKCoordinateRegionMakeWithDistance(CLLocationCoordinate2DMake(point.latitude, point.longitude), 6_000.0, 6_000.0)
                }
                val search = MKLocalSearch(request = req)
                cont.invokeOnCancellation { search.cancel() }
                search.startWithCompletionHandler { response, _ ->
                    if (!cont.isActive) return@startWithCompletionHandler
                    if (!repository.featureIdentityCurrent(identity)) {
                        cont.resume(null); return@startWithCompletionHandler
                    }
                    val items = (response?.mapItems as? List<*>)
                        ?.mapNotNull { it as? MKMapItem }
                        ?.mapIndexedNotNull { idx, item -> mapItemToPlace(item, idx) }
                        ?.take(10)
                        .orEmpty()
                    cont.resume(items)
                }
            }
        }
    }

    override suspend fun searchProjectionPlaces(
        identity: AppFeatureIdentity,
        city: ProjectionNavCity,
        keyword: String,
    ): List<ProjectionNavPlace>? {
        val trimmed = keyword.trim().take(100)
        if (!repository.featureIdentityCurrent(identity) || trimmed.isBlank()) return null
        return withTimeoutOrNull(12_000L) {
            suspendCancellableCoroutine { cont ->
                val req = MKLocalSearchRequest().apply {
                    naturalLanguageQuery = if (city.name.isNotBlank() && !trimmed.contains(city.name)) {
                        "${city.name} $trimmed"
                    } else trimmed
                }
                val search = MKLocalSearch(request = req)
                cont.invokeOnCancellation { search.cancel() }
                search.startWithCompletionHandler { response, error ->
                    if (!cont.isActive) return@startWithCompletionHandler
                    if (!repository.featureIdentityCurrent(identity)) {
                        cont.resume(null); return@startWithCompletionHandler
                    }
                    if (response == null && error != null) {
                        cont.resume(null); return@startWithCompletionHandler
                    }
                    val items = (response?.mapItems as? List<*>)
                        ?.mapNotNull { it as? MKMapItem }
                        ?.mapIndexedNotNull { idx, item -> mapItemToPlace(item, idx) }
                        ?.take(15)
                        .orEmpty()
                    cont.resume(items)
                }
            }
        }
    }

    override suspend fun planProjectionRoute(
        identity: AppFeatureIdentity,
        origin: HistoryMapPoint,
        destination: HistoryMapPoint,
        mode: ProjectionNavMode,
    ): ProjectionNavRoute? {
        if (!repository.featureIdentityCurrent(identity) ||
            !validCoord(origin.latitude, origin.longitude) ||
            !validCoord(destination.latitude, destination.longitude)) return null
        val (origLat, origLon) = gcj02ToWgs84(origin.latitude, origin.longitude)
        val (destLat, destLon) = gcj02ToWgs84(destination.latitude, destination.longitude)
        val usedMode = if (mode == ProjectionNavMode.Bicycle) ProjectionNavMode.Bicycle else ProjectionNavMode.Driving
        return withTimeoutOrNull(15_000L) {
            suspendCancellableCoroutine { cont ->
                val req = MKDirectionsRequest().apply {
                    source = MKMapItem(placemark = MKPlacemark(coordinate = CLLocationCoordinate2DMake(origLat, origLon), addressDictionary = null))
                    this.destination = MKMapItem(placemark = MKPlacemark(coordinate = CLLocationCoordinate2DMake(destLat, destLon), addressDictionary = null))
                    transportType = if (usedMode == ProjectionNavMode.Bicycle) MKDirectionsTransportTypeWalking else MKDirectionsTransportTypeAutomobile
                }
                val directions = MKDirections(request = req)
                cont.invokeOnCancellation { directions.cancel() }
                directions.calculateDirectionsWithCompletionHandler { response, _ ->
                    if (!cont.isActive) return@calculateDirectionsWithCompletionHandler
                    if (!repository.featureIdentityCurrent(identity)) {
                        cont.resume(null); return@calculateDirectionsWithCompletionHandler
                    }
                    val route = response?.routes?.firstOrNull() as? MKRoute
                    if (route == null) {
                        cont.resume(null); return@calculateDirectionsWithCompletionHandler
                    }
                    val polyline = route.polyline
                    val rawCount = polyline.pointCount.toInt().coerceAtMost(4_000)
                    val points = if (rawCount >= 2) {
                        memScoped {
                            val coords = allocArray<CLLocationCoordinate2D>(rawCount)
                            polyline.getCoordinates(coords, range = NSMakeRange(0u.convert(), rawCount.convert()))
                            // 中国大陆 Apple MapKit 路线折线坐标已为 GCJ-02（与 MKMapView 叠加层一致）
                            List(rawCount) { idx ->
                                HistoryMapPoint(coords[idx].latitude, coords[idx].longitude)
                            }
                        }
                    } else listOf(origin, destination)
                    val steps = (route.steps as? List<*>)
                        ?.mapNotNull { it as? MKRouteStep }
                        ?.mapNotNull { step ->
                            val text = step.instructions.trim()
                            if (text.isBlank()) null
                            else ProjectionNavStep(
                                instruction = text,
                                distanceMeters = step.distance.roundToLong().coerceAtLeast(0L),
                                action = inferStepAction(text),
                                road = "",
                            )
                        }
                        .orEmpty()
                    cont.resume(
                        ProjectionNavRoute(
                            points = points,
                            distanceMeters = route.distance.roundToLong().coerceAtLeast(0L),
                            durationSeconds = route.expectedTravelTime.roundToLong().coerceAtLeast(60L),
                            steps = steps,
                            usedMode = usedMode,
                        )
                    )
                }
            }
        }
    }

    private fun inferStepAction(instruction: String): String {
        val text = instruction.lowercase()
        return when {
            "掉头" in instruction || "u-turn" in text -> "U_TURN"
            "左转" in instruction || "向左" in instruction || "turn left" in text || "keep left" in text -> "LEFT"
            "右转" in instruction || "向右" in instruction || "turn right" in text || "keep right" in text -> "RIGHT"
            "到达" in instruction || "目的地" in instruction || "arrive" in text -> "ARRIVE"
            else -> "STRAIGHT"
        }
    }

    @Composable
    override fun rememberDeviceHeading(): State<Double?> {
        val heading = remember { mutableStateOf<Double?>(null) }
        DisposableEffect(Unit) {
            if (!CLLocationManager.headingAvailable()) {
                onDispose { }
            } else {
                val manager = CLLocationManager()
                val delegate = IosLocationDelegate(
                    onResult = { _, _, _ -> },
                    onHeading = { deg -> heading.value = deg },
                    onError = {},
                )
                manager.delegate = delegate
                manager.headingFilter = 2.0
                manager.startUpdatingHeading()
                onDispose {
                    manager.stopUpdatingHeading()
                    manager.delegate = null
                }
            }
        }
        return heading
    }

    @Composable
    override fun ProjectionMap3D(request: ProjectionMapRequest, modifier: Modifier) {
        if (!request.visible || !repository.featureIdentityCurrent(request.identity)) return
        val origin = request.origin ?: request.destination?.point ?: request.route.firstOrNull() ?: return
        val mapRequest = HistoryMapRequest(
            identity = request.identity,
            visible = true,
            latitude = origin.latitude,
            longitude = origin.longitude,
            track = request.route,
            interactive = request.interactive,
            rideVisible = request.route.isNotEmpty(),
            darkMode = request.dark,
            zoom = request.zoom,
        )
        IosInteractiveMapView(mapRequest, locationActive = false, modifier = modifier)
    }

    @Composable
    override fun MapSurface(request: HistoryMapRequest, modifier: Modifier) {
        val app by repository.state.collectAsState()
        // Hidden location is a privacy session: do not render cached tiles or keep the marker alive.
        LaunchedEffect(app.mapVisible) { if (!app.mapVisible) IosMapSnapshotRenderer.clear() }
        if (!request.visible) return
        if (request.track.isNotEmpty() && !request.rideVisible) return
        val parkingVisible = app.parkingVisible(request.identity, request.parkingVisit)
        if (!(parkingVisible || (request.rideVisible && request.track.isNotEmpty()))) return
        if (!repository.featureIdentityCurrent(request.identity)) return
        // Only non-interactive cards use snapshots. Both detail maps need MapKit gestures.
        if (!request.interactive) {
            IosStaticSnapshotMap(request, modifier)
            return
        }
        val window = LocalWindowInfo.current
        val locationActive = request.locationActive && parkingVisible && window.isWindowFocused
        IosInteractiveMapView(request, locationActive = locationActive, modifier = modifier)
    }

    @Composable
    private fun IosInteractiveMapView(request: HistoryMapRequest, locationActive: Boolean, modifier: Modifier) {
        val isDark = request.darkMode ?: COUITheme.colorScheme.isDark
        // Recreate the UIKit interop tree with the holder so identity changes cannot leave
        // an old map view bound to a new holder/delegate.
        key(request.identity) {
            val holder = remember { IosMapHolder() }
            val latestOnLocation by rememberUpdatedState(request.onLocation)

            DisposableEffect(holder) {
                onDispose { holder.dispose() }
            }

            LaunchedEffect(holder, locationActive, request.locate) {
                if (locationActive) holder.startLocationUpdates { state -> latestOnLocation?.invoke(state) }
                else holder.stopLocationUpdates()
            }

            UIKitView(
                modifier = modifier,
                factory = {
                    holder.createMapView(request, isDark)
                },
                update = { mapView ->
                    holder.updateMapView(mapView, request, isDark)
                },
            )
        }
    }
    @Composable
    private fun IosStaticSnapshotMap(request: HistoryMapRequest, modifier: Modifier) {
        val isDark = request.darkMode ?: COUITheme.colorScheme.isDark
        val density = LocalDensity.current.density.coerceAtLeast(1f)
        var sizePx by remember { mutableStateOf(0 to 0) }
        var bitmap by remember(request.identity, request.track) { mutableStateOf<ImageBitmap?>(null) }
        LaunchedEffect(request.identity, request.latitude, request.longitude, request.track, request.zoom, request.satellite, isDark, sizePx) {
            val widthPt = (sizePx.first / density).toDouble()
            val heightPt = (sizePx.second / density).toDouble()
            if (widthPt < 32.0 || heightPt < 32.0) return@LaunchedEffect
            IosMapSnapshotRenderer.render(request, widthPt, heightPt, isDark)?.let { bitmap = it }
        }

        Box(
            modifier = modifier.onSizeChanged { sz ->
                if (sz.width > 0 && sz.height > 0) sizePx = sz.width to sz.height
            },
        ) {
            val img = bitmap
            if (img != null) {
                Image(
                    bitmap = img,
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }
    }
}

private class IosMapHolder {
    private var mapDelegate: IosMapViewDelegate? = null
    private var attachedMapView: MKMapView? = null
    private var locationManager: CLLocationManager? = null
    private var locationDelegate: IosLocationDelegate? = null
    private var lastCarCoord: Pair<Double, Double>? = null
    private var lastUserCoord: Pair<Double, Double>? = null
    private var lastUserWgs: Pair<Double, Double>? = null
    private var lastTrack: List<HistoryMapPoint>? = null
    private var lastRecenter: Int = -1
    private var lastViewportActionId: Int = -1
    private var lastPlayhead: HistoryMapPoint? = null
    private var hasPositionedCamera: Boolean = false
    private var carAnnotation: MKPointAnnotation? = null
    private var playheadAnnotation: MKPointAnnotation? = null
    private var startAnnotation: MKPointAnnotation? = null
    private var endAnnotation: MKPointAnnotation? = null
    private var lastTrackBounds: CValue<MKMapRect>? = null
    private var lastTrackRegion: CValue<MKCoordinateRegion>? = null
    private var lastTrackUsesRegion: Boolean = false
    private var lastPlayheadCoord: Pair<Double, Double>? = null
    private var lastFollowPlayhead: Boolean = false
    private var activeDirections: MKDirections? = null
    private var walkingRouteOverlay: MKPolyline? = null
    private var lastWalkingRouteKey: String = ""
    private var locationActive: Boolean = false
    private var locationCallback: ((HistoryMapLocationState) -> Unit)? = null
    private var currentHeading: Double? = null
    private var hasUserFix: Boolean = false
    private var userAnnotation: MKPointAnnotation? = null
    private var userLocationEnabled: Boolean = false
    private var lastWalkingUserWgs: Pair<Double, Double>? = null
    private var lastWalkingCarWgs: Pair<Double, Double>? = null

    private fun updateUserAnnotation(mapView: MKMapView) {
        val coord = lastUserCoord
        val visible = userLocationEnabled && hasUserFix && coord != null
        val existing = userAnnotation
        if (!visible) {
            if (existing != null) {
                mapView.removeAnnotation(existing)
                userAnnotation = null
            }
            return
        }
        val target = CLLocationCoordinate2DMake(coord!!.first, coord.second)
        if (existing == null) {
            userAnnotation = MKPointAnnotation().apply {
                setCoordinate(target)
                setTitle("我的位置")
                mapView.addAnnotation(this)
            }
        } else {
            existing.setCoordinate(target)
        }
    }

    fun createMapView(request: HistoryMapRequest, isDark: Boolean): MKMapView {
        val mapView = LayoutAwareMapView(
            frame = CGRectMake(0.0, 0.0, 360.0, 360.0),
            onValidBounds = { view -> reapplyPendingViewport(view) },
        )
        // 透明底 + 非不透明：避免未及时加载瓦片时整块渲染成黑色。
        mapView.opaque = false
        mapView.backgroundColor = UIColor.clearColor
        mapView.overrideUserInterfaceStyle = if (isDark) {
            UIUserInterfaceStyle.UIUserInterfaceStyleDark
        } else {
            UIUserInterfaceStyle.UIUserInterfaceStyleLight
        }
        attachedMapView = mapView
        val delegate = IosMapViewDelegate()
        mapDelegate = delegate
        mapView.delegate = delegate
        mapView.showsCompass = request.interactive
        mapView.showsScale = request.interactive
        mapView.showsUserLocation = false
        mapView.showsBuildings = true
        mapView.showsPointsOfInterest = true
        mapView.pointOfInterestFilter = null
        applyInteraction(mapView, request.interactive)
        updateMapView(mapView, request, isDark)
        return mapView
    }

    private fun reapplyPendingViewport(mapView: MKMapView) {
        val region = lastTrackRegion
        if (lastTrackUsesRegion && region != null) {
            mapView.setRegion(region, animated = false)
            return
        }
        val bounds = lastTrackBounds
        if (bounds != null) {
            mapView.setVisibleMapRect(bounds, edgePadding = UIEdgeInsetsMake(32.0, 32.0, 32.0, 32.0), animated = false)
            return
        }
        if (region != null) {
            mapView.setRegion(region, animated = false)
            return
        }
        val car = lastCarCoord
        if (car != null && !hasPositionedCamera) {
            centerOn(mapView, car.first, car.second, 16.0)
            hasPositionedCamera = true
        }
    }

    private fun applyInteraction(mapView: MKMapView, interactive: Boolean) {
        mapView.scrollEnabled = interactive
        mapView.zoomEnabled = interactive
        mapView.rotateEnabled = interactive
        mapView.pitchEnabled = interactive
        mapView.userInteractionEnabled = interactive
    }

    fun updateMapView(mapView: MKMapView, request: HistoryMapRequest, isDark: Boolean) {
        mapView.overrideUserInterfaceStyle = if (isDark) {
            UIUserInterfaceStyle.UIUserInterfaceStyleDark
        } else {
            UIUserInterfaceStyle.UIUserInterfaceStyleLight
        }
        applyInteraction(mapView, request.interactive)
        mapView.showsCompass = request.interactive
        mapView.showsScale = request.interactive
        val targetMapType = if (request.satellite) MKMapTypeHybrid else MKMapTypeStandard
        if (mapView.mapType != targetMapType) mapView.mapType = targetMapType
        // Draw the user marker from the same GCJ-02 CoreLocation stream as the camera and address.
        // Leaving MapKit's own showsUserLocation enabled creates a second, WGS-84 source that
        // jumps between MapKit's internal fixes and the converted coordinate.
        mapView.showsUserLocation = false
        userLocationEnabled = locationActive &&
            (request.mode == HistoryMapMode.Me || request.mode == HistoryMapMode.Both)
        updateUserAnnotation(mapView)

        // 1. Vehicle marker
        val lat = request.latitude?.takeIf { it.isFinite() && it in -90.0..90.0 && (it != 0.0 || request.longitude != 0.0) }
        val lon = request.longitude?.takeIf { it.isFinite() && it in -180.0..180.0 }
        // Service coordinates already match the China MapKit basemap; do not invert them for overlays.
        val carCoord = if (lat != null && lon != null) lat to lon else null
        if (carCoord != lastCarCoord) {
            val positionChanged = lastCarCoord != null
            if (carCoord == null) {
                carAnnotation?.let { mapView.removeAnnotation(it) }
                carAnnotation = null
            } else {
                val coordinate = CLLocationCoordinate2DMake(carCoord.first, carCoord.second)
                val existing = carAnnotation
                if (existing == null) {
                    carAnnotation = MKPointAnnotation().apply {
                        setCoordinate(coordinate)
                        setTitle("车辆位置")
                        mapView.addAnnotation(this)
                    }
                } else {
                    existing.setCoordinate(coordinate)
                }
            }
            lastCarCoord = carCoord
            if (carCoord != null && (!hasPositionedCamera || !request.preserveViewportOnPositionUpdate || !positionChanged)) {
                centerOn(mapView, carCoord.first, carCoord.second, request.zoom)
                hasPositionedCamera = true
            }
        }

        // 2. Track polylines (segmented at gapBefore, with per-point speed for MKGradientPolylineRenderer)
        // The player remembers one immutable point list per trip. Avoid walking it on every tick.
        if (request.track !== lastTrack) {
            lastTrack = request.track
            mapView.removeOverlays(mapView.overlays)
            activeDirections?.cancel()
            activeDirections = null
            walkingRouteOverlay = null
            lastWalkingRouteKey = ""
            mapDelegate?.clearSpeedProfiles()
            lastTrackBounds = null
            lastTrackRegion = null
            lastTrackUsesRegion = false
            lastPlayhead = null
            lastPlayheadCoord = null
            lastFollowPlayhead = false
            val validTrack = request.track.filter(::isValidTrackPoint)
            val endpoints = rideTrackEndpoints(validTrack)
            val mapTrack = validTrack.map { it.latitude to it.longitude }
            if (endpoints.isEmpty()) {
                startAnnotation?.let { mapView.removeAnnotation(it) }
                endAnnotation?.let { mapView.removeAnnotation(it) }
                startAnnotation = null
                endAnnotation = null
            } else {
                val start = endpoints.first()
                startAnnotation = upsertTrackAnnotation(
                    mapView = mapView,
                    existing = startAnnotation,
                    latitude = start.latitude,
                    longitude = start.longitude,
                    title = "轨迹起点",
                )
                val end = endpoints.getOrNull(1)
                if (end != null) {
                    endAnnotation = upsertTrackAnnotation(
                        mapView = mapView,
                        existing = endAnnotation,
                        latitude = end.latitude,
                        longitude = end.longitude,
                        title = "轨迹终点",
                    )
                } else {
                    endAnnotation?.let { mapView.removeAnnotation(it) }
                    endAnnotation = null
                }
            }
            if (validTrack.isNotEmpty()) {
                val minLat = mapTrack.minOf { it.first }
                val maxLat = mapTrack.maxOf { it.first }
                val minLon = mapTrack.minOf { it.second }
                val maxLon = mapTrack.maxOf { it.second }
                lastTrackRegion = MKCoordinateRegionMake(
                    CLLocationCoordinate2DMake((minLat + maxLat) / 2.0, (minLon + maxLon) / 2.0),
                    MKCoordinateSpanMake(
                        ((maxLat - minLat) * 1.6).coerceAtLeast(0.004),
                        ((maxLon - minLon) * 1.6).coerceAtLeast(0.004),
                    ),
                )
                val segments = mutableListOf<MutableList<Triple<Double, Double, Double?>>>()
                var pendingGap = false
                var validIndex = 0
                for (pt in request.track) {
                    if (!isValidTrackPoint(pt)) {
                        pendingGap = true
                        continue
                    }
                    if (segments.isEmpty() || pendingGap || pt.gapBefore) segments.add(mutableListOf())
                    pendingGap = false
                    val (mapLat, mapLon) = mapTrack[validIndex++]
                    segments.last().add(Triple(mapLat, mapLon, pt.speedKmh))
                }
                var boundingRect: CValue<MKMapRect>? = null
                for (seg in segments) {
                    if (seg.size < 2) continue
                    memScoped {
                        val coords = allocArray<CLLocationCoordinate2D>(seg.size)
                        seg.forEachIndexed { i, (sLat, sLon, _) ->
                            coords[i].latitude = sLat
                            coords[i].longitude = sLon
                        }
                        val polyline = MKPolyline.polylineWithCoordinates(coords, count = seg.size.convert())
                        mapDelegate?.registerSpeedProfile(polyline, seg.map { it.third })
                        mapView.addOverlay(polyline)
                        val r = polyline.boundingMapRect
                        boundingRect = if (boundingRect == null) r else MKMapRectUnion(boundingRect!!, r)
                    }
                }
                lastTrackBounds = boundingRect
                lastTrackUsesRegion = segments.any { it.size < 2 } || minLat == maxLat || minLon == maxLon
                if (lastTrackUsesRegion) {
                    lastTrackRegion?.let { region ->
                        mapView.setRegion(region, animated = false)
                        hasPositionedCamera = true
                    }
                } else {
                    boundingRect?.let { rect ->
                        mapView.setVisibleMapRect(rect, edgePadding = UIEdgeInsetsMake(32.0, 32.0, 32.0, 32.0), animated = false)
                        hasPositionedCamera = true
                    } ?: lastTrackRegion?.let { region ->
                        mapView.setRegion(region, animated = false)
                        hasPositionedCamera = true
                    }
                }
            }
        }

        // 3. Playhead marker + 3D heading-follow camera
        if (request.playhead != lastPlayhead || request.followPlayhead != lastFollowPlayhead) {
            lastPlayhead = request.playhead
            val ph = request.playhead
            if (ph != null && isValidTrackPoint(ph)) {
                val pLat = ph.latitude
                val pLon = ph.longitude
                val prev = lastPlayheadCoord
                val moved = prev == null || prev.first != pLat || prev.second != pLon
                lastPlayheadCoord = pLat to pLon
                val shouldFollow = request.followPlayhead && (!lastFollowPlayhead || moved)
                if (shouldFollow && shouldMoveFollowCenter(mapView, pLat, pLon)) {
                    // Keep the user's fitted/zoomed span and recenter only after the playhead leaves
                    // the inner viewport. This avoids restarting MapKit camera animation on every tick.
                    followCenterKeepingZoom(mapView, pLat, pLon)
                }
                lastFollowPlayhead = request.followPlayhead
                // One reusable pin: removing and re-adding it on every tick made MapKit rebuild the
                // annotation view per frame, which is what turned replay into a stutter.
                val existing = playheadAnnotation
                if (existing == null) {
                    playheadAnnotation = MKPointAnnotation().apply {
                        setCoordinate(CLLocationCoordinate2DMake(pLat, pLon))
                        setTitle("回放位置")
                        mapView.addAnnotation(this)
                    }
                } else if (moved) {
                    existing.setCoordinate(CLLocationCoordinate2DMake(pLat, pLon))
                }
            } else {
                playheadAnnotation?.let { mapView.removeAnnotation(it) }
                playheadAnnotation = null
                lastPlayheadCoord = null
                lastFollowPlayhead = false
            }
        }

        // 4. Walking directions route in Both mode (car + user)
        updateWalkingDirections(mapView, request.mode, carCoord?.let { gcj02ToWgs84(it.first, it.second) }, lastUserWgs)

        // 5. Explicit recenter / mode change
        if (request.recenter != lastRecenter) {
            lastRecenter = request.recenter
            fitMode(mapView, request.mode, carCoord, lastUserCoord, request.zoom)
        }

        // 5. Explicit viewport actions
        if (request.viewportActionId != lastViewportActionId && request.viewportAction.isNotBlank()) {
            lastViewportActionId = request.viewportActionId
            when (request.viewportAction) {
                "recenter_vehicle" -> carCoord?.let { centerOn(mapView, it.first, it.second, request.zoom) }
                "recenter_me" -> lastUserCoord?.let { centerOn(mapView, it.first, it.second, request.zoom) }
                "fit" -> {
                    val region = lastTrackRegion
                    if (lastTrackUsesRegion && region != null) mapView.setRegion(region, animated = true)
                    else lastTrackBounds?.let { rect ->
                        mapView.setVisibleMapRect(rect, edgePadding = UIEdgeInsetsMake(32.0, 32.0, 32.0, 32.0), animated = true)
                    } ?: region?.let { mapView.setRegion(it, animated = true) }
                }
                "zoom_in" -> zoomBy(mapView, 0.5)
                "zoom_out" -> zoomBy(mapView, 2.0)
            }
        }
    }

    private fun isValidTrackPoint(point: HistoryMapPoint): Boolean =
        point.latitude.isFinite() && point.latitude in -90.0..90.0 &&
            point.longitude.isFinite() && point.longitude in -180.0..180.0

    private fun upsertTrackAnnotation(
        mapView: MKMapView,
        existing: MKPointAnnotation?,
        latitude: Double,
        longitude: Double,
        title: String,
    ): MKPointAnnotation {
        val annotation = existing ?: MKPointAnnotation()
        annotation.setTitle(title)
        annotation.setCoordinate(CLLocationCoordinate2DMake(latitude, longitude))
        if (existing == null) mapView.addAnnotation(annotation)
        return annotation
    }

    private fun shouldMoveFollowCenter(mapView: MKMapView, lat: Double, lon: Double): Boolean =
        mapView.region.useContents {
            var lonDelta = abs(center.longitude - lon)
            if (lonDelta > 180.0) lonDelta = 360.0 - lonDelta
            abs(center.latitude - lat) > max(span.latitudeDelta * 0.30, 1e-5) ||
                lonDelta > max(span.longitudeDelta * 0.30, 1e-5)
        }

    private fun followCenterKeepingZoom(mapView: MKMapView, lat: Double, lon: Double) {
        mapView.region.useContents {
            val center = CLLocationCoordinate2DMake(lat, lon)
            val currentSpan = MKCoordinateSpanMake(span.latitudeDelta, span.longitudeDelta)
            mapView.setRegion(MKCoordinateRegionMake(center, currentSpan), animated = false)
        }
    }

    private fun centerOn(mapView: MKMapView, lat: Double, lon: Double, zoom: Double) {
        val spanMeters = (1200.0 * 2.0.pow(16.0 - zoom)).coerceIn(100.0, 50_000.0)
        val region = MKCoordinateRegionMakeWithDistance(CLLocationCoordinate2DMake(lat, lon), spanMeters, spanMeters)
        mapView.setRegion(region, animated = true)
    }

    private fun zoomBy(mapView: MKMapView, factor: Double) {
        mapView.region.useContents {
            val nextLat = (span.latitudeDelta * factor).coerceIn(0.0005, 60.0)
            val nextLon = (span.longitudeDelta * factor).coerceIn(0.0005, 60.0)
            val nextRegion = MKCoordinateRegionMake(
                CLLocationCoordinate2DMake(center.latitude, center.longitude),
                MKCoordinateSpanMake(nextLat, nextLon),
            )
            mapView.setRegion(nextRegion, animated = true)
        }
    }

    private fun fitMode(
        mapView: MKMapView,
        mode: HistoryMapMode?,
        carCoord: Pair<Double, Double>?,
        userCoord: Pair<Double, Double>?,
        zoom: Double,
    ) {
        when (mode) {
            HistoryMapMode.Me -> userCoord?.let { centerOn(mapView, it.first, it.second, zoom) }
            HistoryMapMode.Both -> {
                if (carCoord != null && userCoord != null) {
                    val midLat = (carCoord.first + userCoord.first) / 2.0
                    val midLon = (carCoord.second + userCoord.second) / 2.0
                    // Keep nearby parking points in a neighborhood view instead of the former 0.004° city span.
                    val latDelta = (abs(carCoord.first - userCoord.first) * 1.6).coerceAtLeast(0.001)
                    val lonDelta = (abs(carCoord.second - userCoord.second) * 1.6).coerceAtLeast(0.001)
                    mapView.setRegion(
                        MKCoordinateRegionMake(
                            CLLocationCoordinate2DMake(midLat, midLon),
                            MKCoordinateSpanMake(latDelta, lonDelta),
                        ),
                        animated = true,
                    )
                } else {
                    (carCoord ?: userCoord)?.let { centerOn(mapView, it.first, it.second, zoom) }
                }
            }
            else -> carCoord?.let { centerOn(mapView, it.first, it.second, zoom) }
        }
    }

    fun startLocationUpdates(callback: (HistoryMapLocationState) -> Unit) {
        locationCallback = callback
        if (locationActive) {
            // A retry after a location error or permission change must restart the same manager.
            val mgr = locationManager ?: return
            if (mgr.authorizationStatus == kCLAuthorizationStatusAuthorizedAlways ||
                mgr.authorizationStatus == kCLAuthorizationStatusAuthorizedWhenInUse) {
                callback(HistoryMapLocationState(point = lastUserCoord?.let { HistoryMapPoint(it.first, it.second) }, locating = true, headingDegrees = currentHeading))
                mgr.startUpdatingLocation()
                if (CLLocationManager.headingAvailable()) mgr.startUpdatingHeading()
            }
            return
        }
        if (!CLLocationManager.locationServicesEnabled()) {
            callback(HistoryMapLocationState(error = HistoryMapLocationError.NoService))
            return
        }
        locationActive = true
        val mgr = locationManager ?: CLLocationManager().also {
            it.desiredAccuracy = kCLLocationAccuracyBest
            // Throttle fixes to match the Android 1 s / 1 m listener and avoid GPS jitter.
            it.distanceFilter = 1.0
            it.headingFilter = 5.0
            it.pausesLocationUpdatesAutomatically = false
            locationManager = it
        }
        val delegate = IosLocationDelegate(
            onResult = result@{ wgsLat, wgsLon, bearing ->
                if (!locationActive) return@result
                lastUserWgs = wgsLat to wgsLon
                val (gcjLat, gcjLon) = wgs84ToGcj02(wgsLat, wgsLon)
                lastUserCoord = gcjLat to gcjLon
                hasUserFix = true
                val heading = currentHeading ?: bearing
                attachedMapView?.let { map ->
                    updateUserAnnotation(map)
                    mapDelegate?.setUserHeading(map, userAnnotation, heading)
                }
                locationCallback?.invoke(HistoryMapLocationState(
                    point = HistoryMapPoint(gcjLat, gcjLon), locating = false, error = null, headingDegrees = heading,
                ))
            },
            onHeading = heading@{ heading ->
                if (!locationActive) return@heading
                currentHeading = heading
                attachedMapView?.let { map -> mapDelegate?.setUserHeading(map, userAnnotation, heading) }
                // A compass update is not a position; report only a fix that was actually received.
                locationCallback?.invoke(HistoryMapLocationState(
                    point = if (hasUserFix) lastUserCoord?.let { HistoryMapPoint(it.first, it.second) } else null,
                    locating = !hasUserFix, error = null, headingDegrees = heading,
                ))
            },
            onError = error@{ err ->
                if (!locationActive) return@error
                // Transient CoreLocation unknown errors must not end locating; keep waiting for a fix.
                if (err == HistoryMapLocationError.Timeout) return@error
                if (err == HistoryMapLocationError.Permission) locationActive = false
                locationCallback?.invoke(HistoryMapLocationState(
                    point = lastUserCoord?.let { HistoryMapPoint(it.first, it.second) }, locating = false, error = err, headingDegrees = currentHeading,
                ))
            },
            onAuthorizationChanged = auth@{ status, manager ->
                if (!locationActive) return@auth
                when (status) {
                    kCLAuthorizationStatusAuthorizedAlways, kCLAuthorizationStatusAuthorizedWhenInUse -> {
                        locationCallback?.invoke(HistoryMapLocationState(point = lastUserCoord?.let { HistoryMapPoint(it.first, it.second) }, locating = lastUserCoord == null, headingDegrees = currentHeading))
                        manager.startUpdatingLocation()
                        if (CLLocationManager.headingAvailable()) manager.startUpdatingHeading()
                    }
                    kCLAuthorizationStatusDenied, kCLAuthorizationStatusRestricted -> {
                        locationActive = false
                        manager.stopUpdatingLocation()
                        manager.stopUpdatingHeading()
                        locationCallback?.invoke(HistoryMapLocationState(point = lastUserCoord?.let { HistoryMapPoint(it.first, it.second) }, locating = false, error = HistoryMapLocationError.Permission, headingDegrees = currentHeading))
                    }
                    else -> Unit
                }
            },
        )
        locationDelegate = delegate
        mgr.delegate = delegate
        when (mgr.authorizationStatus) {
            kCLAuthorizationStatusDenied, kCLAuthorizationStatusRestricted -> {
                locationActive = false
                callback(HistoryMapLocationState(point = lastUserCoord?.let { HistoryMapPoint(it.first, it.second) }, locating = false, error = HistoryMapLocationError.Permission))
            }
            kCLAuthorizationStatusNotDetermined -> {
                callback(HistoryMapLocationState(point = lastUserCoord?.let { HistoryMapPoint(it.first, it.second) }, locating = true, headingDegrees = currentHeading))
                mgr.requestWhenInUseAuthorization()
            }
            else -> {
                callback(HistoryMapLocationState(point = lastUserCoord?.let { HistoryMapPoint(it.first, it.second) }, locating = true, headingDegrees = currentHeading))
                mgr.startUpdatingLocation()
                if (CLLocationManager.headingAvailable()) mgr.startUpdatingHeading()
            }
        }
    }

    fun stopLocationUpdates() {
        locationActive = false
        locationManager?.stopUpdatingLocation()
        locationManager?.stopUpdatingHeading()
        locationManager?.delegate = null
        locationManager = null
        locationDelegate = null
        locationCallback = null
        currentHeading = null
        // Drop old fixes on session end so a later foreground entry starts from locating.
        hasUserFix = false
        attachedMapView?.let { map ->
            userAnnotation?.let { map.removeAnnotation(it) }
            userAnnotation = null
            mapDelegate?.setUserHeading(map, null, null)
        }
    }
    private fun clearWalkingDirections(mapView: MKMapView) {
        activeDirections?.cancel()
        activeDirections = null
        walkingRouteOverlay?.let { mapView.removeOverlay(it) }
        walkingRouteOverlay = null
        lastWalkingRouteKey = ""
    }

    private fun updateWalkingDirections(
        mapView: MKMapView,
        mode: HistoryMapMode?,
        carWgs: Pair<Double, Double>?,
        userWgs: Pair<Double, Double>?,
    ) {
        if (mode != HistoryMapMode.Both || carWgs == null || userWgs == null) {
            clearWalkingDirections(mapView)
            lastWalkingUserWgs = null
            lastWalkingCarWgs = null
            return
        }
        val key = userWgs.first.toString() + "," + userWgs.second + "->" + carWgs.first + "," + carWgs.second
        if (key == lastWalkingRouteKey) return
        // GPS fixes arrive every second. Do not re-request the walking route for every
        // negligible drift (~1 m); refresh only after meaningful movement or a car change.
        val previousCar = lastWalkingCarWgs
        val previousUser = lastWalkingUserWgs
        if (previousCar == carWgs && previousUser != null && distanceMeters(previousUser, userWgs) < 80.0) return
        clearWalkingDirections(mapView)
        lastWalkingRouteKey = key
        lastWalkingUserWgs = userWgs
        lastWalkingCarWgs = carWgs
        val req = MKDirectionsRequest().apply {
            // MKDirections uses WGS-84 inputs, separately from the GCJ-02 custom map overlays.
            source = MKMapItem(placemark = MKPlacemark(coordinate = CLLocationCoordinate2DMake(userWgs.first, userWgs.second), addressDictionary = null))
            destination = MKMapItem(placemark = MKPlacemark(coordinate = CLLocationCoordinate2DMake(carWgs.first, carWgs.second), addressDictionary = null))
            transportType = MKDirectionsTransportTypeWalking
        }
        val directions = MKDirections(request = req)
        activeDirections = directions
        directions.calculateDirectionsWithCompletionHandler { response, _ ->
            if (activeDirections !== directions) return@calculateDirectionsWithCompletionHandler
            activeDirections = null
            val route = response?.routes?.firstOrNull() as? MKRoute
            if (route == null) {
                // A failed request must be retryable for the same coordinates.
                clearWalkingDirections(mapView)
                lastWalkingUserWgs = null
                lastWalkingCarWgs = null
                return@calculateDirectionsWithCompletionHandler
            }
            val poly = route.polyline
            poly.setTitle("walking_route")
            walkingRouteOverlay = poly
            mapView.addOverlay(poly)
        }
    }

    private fun distanceMeters(a: Pair<Double, Double>, b: Pair<Double, Double>): Double {
        val dLat = (b.first - a.first) * PI / 180.0
        val dLon = (b.second - a.second) * PI / 180.0
        val x = sin(dLat / 2.0) * sin(dLat / 2.0) +
            cos(a.first * PI / 180.0) * cos(b.first * PI / 180.0) * sin(dLon / 2.0) * sin(dLon / 2.0)
        return 6_371_000.0 * 2.0 * atan2(sqrt(x.coerceIn(0.0, 1.0)), sqrt((1.0 - x).coerceIn(0.0, 1.0)))
    }

    private fun bearingDegrees(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double {
        val phi1 = lat1 * PI / 180.0
        val phi2 = lat2 * PI / 180.0
        val dLambda = (lon2 - lon1) * PI / 180.0
        val y = sin(dLambda) * cos(phi2)
        val x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLambda)
        return ((atan2(y, x) * 180.0 / PI) + 360.0) % 360.0
    }

    fun dispose() {
        activeDirections?.cancel()
        activeDirections = null
        stopLocationUpdates()
        userAnnotation = null
        attachedMapView?.let { map ->
            map.delegate = null
            map.removeAnnotations(map.annotations)
            map.removeOverlays(map.overlays)
        }
        attachedMapView = null
        mapDelegate = null
    }
}

private class LayoutAwareMapView(
    frame: CValue<CGRect>,
    private val onValidBounds: (MKMapView) -> Unit,
) : MKMapView(frame = frame) {
    private var lastLayoutSize: Pair<Int, Int> = 0 to 0

    override fun layoutSubviews() {
        super.layoutSubviews()
        val size = bounds.useContents { size.width.toInt() to size.height.toInt() }
        if (size.first > 16 && size.second > 16 && size != lastLayoutSize) {
            lastLayoutSize = size
            onValidBounds(this)
        }
    }
}

private object IosMapSnapshotRenderer {
    private const val MAX_CACHE_ENTRIES = 24
    private val cache = LinkedHashMap<String, ImageBitmap>()

    fun clear() {
        cache.clear()
    }

    suspend fun render(
        request: HistoryMapRequest,
        widthPt: Double,
        heightPt: Double,
        isDark: Boolean,
    ): ImageBitmap? {
        val validTrack = request.track.filter {
            it.latitude.isFinite() && it.latitude in -90.0..90.0 &&
                it.longitude.isFinite() && it.longitude in -180.0..180.0
        }
        val region: CValue<MKCoordinateRegion>
        val cacheKey: String
        val identityKey = request.identity.hashCode().toString()
        if (validTrack.isNotEmpty()) {
            val mapPoints = validTrack.map { it.latitude to it.longitude }
            val minLat = mapPoints.minOf { it.first }
            val maxLat = mapPoints.maxOf { it.first }
            val minLon = mapPoints.minOf { it.second }
            val maxLon = mapPoints.maxOf { it.second }
            val centerLat = (minLat + maxLat) / 2.0
            val centerLon = (minLon + maxLon) / 2.0
            val spanLat = ((maxLat - minLat) * 1.45).coerceAtLeast(0.004)
            val spanLon = ((maxLon - minLon) * 1.45).coerceAtLeast(0.004)
            region = MKCoordinateRegionMake(CLLocationCoordinate2DMake(centerLat, centerLon), MKCoordinateSpanMake(spanLat, spanLon))
            cacheKey = identityKey + ":track:" + validTrack.hashCode() + ":" + request.satellite + ":" + isDark + ":" + widthPt.toInt() + "x" + heightPt.toInt()
        } else {
            val lat = request.latitude?.takeIf { it.isFinite() && it in -90.0..90.0 && (it != 0.0 || request.longitude != 0.0) } ?: return null
            val lon = request.longitude?.takeIf { it.isFinite() && it in -180.0..180.0 } ?: return null
            val spanMeters = (1200.0 * 2.0.pow(16.0 - request.zoom)).coerceIn(200.0, 50_000.0)
            region = MKCoordinateRegionMakeWithDistance(CLLocationCoordinate2DMake(lat, lon), spanMeters, spanMeters)
            cacheKey = identityKey + ":pt:" + (lat * 1e5).toInt() + ":" + (lon * 1e5).toInt() + ":" + request.zoom + ":" + request.satellite + ":" + isDark + ":" + widthPt.toInt() + "x" + heightPt.toInt()
        }
        cache[cacheKey]?.let { return it }

        val style = if (isDark) UIUserInterfaceStyle.UIUserInterfaceStyleDark else UIUserInterfaceStyle.UIUserInterfaceStyleLight
        val options = MKMapSnapshotOptions().apply {
            this.region = region
            mapType = if (request.satellite) MKMapTypeHybrid else MKMapTypeStandard
            size = CGSizeMake(widthPt, heightPt)
            scale = UIScreen.mainScreen.scale.coerceAtMost(2.0)
            traitCollection = UITraitCollection.traitCollectionWithUserInterfaceStyle(style)
        }
        val snapshotter = MKMapSnapshotter(options = options)
        val renderedImage = suspendCancellableCoroutine<UIImage?> { cont ->
            cont.invokeOnCancellation { snapshotter.cancel() }
            snapshotter.startWithCompletionHandler { snapshot, _ ->
                if (!cont.isActive) return@startWithCompletionHandler
                if (snapshot == null) {
                    cont.resume(null)
                    return@startWithCompletionHandler
                }
                val finalImg = if (validTrack.size >= 2) drawTrackOnSnapshot(snapshot, validTrack) else snapshot.image
                cont.resume(finalImg)
            }
        } ?: return null
        val bitmap = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
            val pngData = UIImagePNGRepresentation(renderedImage) ?: return@withContext null
            val bytes = pngData.iosBytes(16 * 1024 * 1024)
            runCatching { SkiaImage.makeFromEncoded(bytes).toComposeImageBitmap() }.getOrNull()
        } ?: return null
        if (cache.size >= MAX_CACHE_ENTRIES) {
            val oldest = cache.keys.firstOrNull()
            if (oldest != null) cache.remove(oldest)
        }
        cache[cacheKey] = bitmap
        return bitmap
    }

    private fun drawTrackOnSnapshot(snapshot: MKMapSnapshot, track: List<HistoryMapPoint>): UIImage {
        val base = snapshot.image
        UIGraphicsBeginImageContextWithOptions(base.size, true, base.scale)
        try {
            base.drawAtPoint(CGPointMake(0.0, 0.0))
            val ctx = UIGraphicsGetCurrentContext()
            if (ctx != null) {
                CGContextSetLineWidth(ctx, 3.5)
                CGContextSetLineCap(ctx, CGLineCap.kCGLineCapRound)
                CGContextSetLineJoin(ctx, CGLineJoin.kCGLineJoinRound)
                UIColor.systemBlueColor.setStroke()
                var open = false
                for (pt in track) {
                    val cgPt = snapshot.pointForCoordinate(CLLocationCoordinate2DMake(pt.latitude, pt.longitude))
                    cgPt.useContents {
                        if (!open || pt.gapBefore) {
                            if (open) CGContextStrokePath(ctx)
                            CGContextBeginPath(ctx)
                            CGContextMoveToPoint(ctx, x, y)
                            open = true
                        } else {
                            CGContextAddLineToPoint(ctx, x, y)
                        }
                    }
                }
                if (open) CGContextStrokePath(ctx)
            }
            return UIGraphicsGetImageFromCurrentImageContext() ?: base
        } finally {
            UIGraphicsEndImageContext()
        }
    }
}

private class IosMapViewDelegate : NSObject(), MKMapViewDelegateProtocol {
    private val speedProfiles = LinkedHashMap<MKPolyline, List<Double?>>()
    private var userHeading: Double? = null

    fun clearSpeedProfiles() {
        speedProfiles.clear()
    }

    fun registerSpeedProfile(polyline: MKPolyline, speeds: List<Double?>) {
        speedProfiles[polyline] = speeds
    }
    fun setUserHeading(mapView: MKMapView, annotation: MKPointAnnotation?, heading: Double?) {
        userHeading = heading
        val target = annotation ?: return
        val view = mapView.viewForAnnotation(target) ?: return
        // Never reset an annotation view's frame here: MapKit owns its position.
        view.image = markerUserImage(UIColor.systemPurpleColor, userHeading)
    }

    override fun mapView(mapView: MKMapView, viewForAnnotation: MKAnnotationProtocol): MKAnnotationView? {
        // MapKit's built-in user location is disabled; every marker, including our own
        // GCJ-02 user dot, is an explicit annotation so its projection stays consistent.
        if (viewForAnnotation is MKUserLocation) return null
        val title = viewForAnnotation.title ?: return null
        val style = when (title) {
            // Colored dots stay legible in both map themes without relying on tinted SF Symbols.
            "轨迹起点" -> AnnotationStyle("start", UIColor.systemGreenColor, 0.0, 0.0)
            "轨迹终点" -> AnnotationStyle("end", UIColor.systemRedColor, 0.0, 0.0)
            "回放位置" -> AnnotationStyle("playhead", UIColor.systemBlueColor, 0.0, 0.0)
            "车辆位置" -> AnnotationStyle("vehicle", UIColor.systemOrangeColor, 0.0, 0.0)
            "我的位置" -> AnnotationStyle("user", UIColor.systemPurpleColor, 0.0, 0.0)
            else -> return null
        }
        val reuseIdentifier = "zeeho-map-" + style.key
        val existing = mapView.dequeueReusableAnnotationViewWithIdentifier(reuseIdentifier)
        val view = existing ?: MKAnnotationView(annotation = viewForAnnotation, reuseIdentifier = reuseIdentifier)
        view.annotation = viewForAnnotation
        val markerSize = if (title == "我的位置") 64.0 else 24.0
        // Only initialize a new annotation view's size; changing the frame on a reused view
        // moves its origin to (0, 0) and makes the marker jump away from its coordinate.
        if (existing == null) view.setFrame(CGRectMake(0.0, 0.0, markerSize, markerSize))
        view.image = if (title == "我的位置") markerUserImage(style.color, userHeading) else markerDotImage(style.color)
        view.canShowCallout = false
        view.centerOffset = CGPointMake(style.centerOffsetX, style.centerOffsetY)
        return view
    }

    private fun markerDotImage(color: UIColor): UIImage {
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(24.0, 24.0), false, UIScreen.mainScreen.scale)
        try {
            val context = UIGraphicsGetCurrentContext() ?: return UIImage()
            CGContextSetFillColorWithColor(context, UIColor.whiteColor.CGColor)
            CGContextFillEllipseInRect(context, CGRectMake(2.0, 2.0, 20.0, 20.0))
            CGContextSetFillColorWithColor(context, color.CGColor)
            CGContextFillEllipseInRect(context, CGRectMake(5.0, 5.0, 14.0, 14.0))
            return UIGraphicsGetImageFromCurrentImageContext() ?: UIImage()
        } finally {
            UIGraphicsEndImageContext()
        }
    }

    private fun markerUserImage(color: UIColor, heading: Double?): UIImage {
        val size = 64.0
        val center = size / 2.0
        val radius = 30.0
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(size, size), false, UIScreen.mainScreen.scale)
        try {
            val context = UIGraphicsGetCurrentContext() ?: return UIImage()
            if (heading != null) {
                CGContextSaveGState(context)
                CGContextTranslateCTM(context, center, center)
                CGContextRotateCTM(context, heading * PI / 180.0)
                CGContextTranslateCTM(context, -center, -center)
                val startAngle = -PI / 2.0 - PI / 6.0
                val endAngle = -PI / 2.0 + PI / 6.0
                for (layer in 8 downTo 1) {
                    val fraction = layer / 8.0
                    val layerRadius = radius * fraction
                    val alpha = 0.025 + (0.075 - 0.025) * (1.0 - fraction)
                    CGContextSetFillColorWithColor(context, color.colorWithAlphaComponent(alpha).CGColor)
                    CGContextBeginPath(context)
                    CGContextMoveToPoint(context, center, center)
                    for (step in 0..16) {
                        val angle = startAngle + (endAngle - startAngle) * step / 16.0
                        CGContextAddLineToPoint(context, center + cos(angle) * layerRadius, center + sin(angle) * layerRadius)
                    }
                    CGContextClosePath(context)
                    CGContextFillPath(context)
                }
                CGContextRestoreGState(context)
            }
            CGContextSetFillColorWithColor(context, UIColor.whiteColor.CGColor)
            CGContextFillEllipseInRect(context, CGRectMake(center - 10.0, center - 10.0, 20.0, 20.0))
            CGContextSetFillColorWithColor(context, color.CGColor)
            CGContextFillEllipseInRect(context, CGRectMake(center - 7.0, center - 7.0, 14.0, 14.0))
            return UIGraphicsGetImageFromCurrentImageContext() ?: UIImage()
        } finally {
            UIGraphicsEndImageContext()
        }
    }

    private data class AnnotationStyle(
        val key: String,
        val color: UIColor,
        val centerOffsetX: Double,
        val centerOffsetY: Double,
    )

    override fun mapView(mapView: MKMapView, rendererForOverlay: MKOverlayProtocol): MKOverlayRenderer {
        val polyline = rendererForOverlay as? MKPolyline
        if (polyline != null) {
            if (polyline.title == "walking_route") {
                return MKPolylineRenderer(polyline = polyline).apply {
                    strokeColor = UIColor.systemGreenColor
                    lineWidth = 4.5
                    lineDashPattern = listOf(NSNumber(double = 8.0), NSNumber(double = 6.0))
                }
            }
            val speeds = speedProfiles[polyline]
            val hasSpeed = speeds != null && speeds.any { it != null && it.isFinite() && it >= 0.0 }
            if (hasSpeed && speeds != null && speeds.size >= 2) {
                val maxStops = 24
                val step = ((speeds.size - 1).toDouble() / (maxStops - 1)).coerceAtLeast(1.0)
                val colors = mutableListOf<UIColor>()
                val locations = mutableListOf<NSNumber>()
                var idx = 0.0
                while (idx < speeds.size - 1) {
                    val i = idx.toInt().coerceIn(0, speeds.lastIndex)
                    colors.add(speedColor(speeds[i] ?: 0.0))
                    locations.add(NSNumber(double = i.toDouble() / (speeds.size - 1).toDouble()))
                    idx += step
                }
                colors.add(speedColor(speeds.last() ?: 0.0))
                locations.add(NSNumber(double = 1.0))
                return MKGradientPolylineRenderer(polyline = polyline).apply {
                    setColors(colors, atLocations = locations)
                    lineWidth = 5.0
                }
            }
            return MKPolylineRenderer(polyline = polyline).apply {
                strokeColor = UIColor.systemBlueColor
                lineWidth = 4.0
            }
        }
        return MKOverlayRenderer(overlay = rendererForOverlay)
    }

    private fun speedColor(kmh: Double): UIColor =
        UIColor.colorWithHue(
            hue = RideTrackPolicy.speedColorHue(kmh).toDouble() / 360.0,
            saturation = 0.8,
            brightness = 0.85,
            alpha = 1.0,
        )
}

private class IosLocationDelegate(
    private val onResult: (Double, Double, Double?) -> Unit,
    private val onHeading: (Double) -> Unit,
    private val onError: (HistoryMapLocationError) -> Unit,
    private val onAuthorizationChanged: (CLAuthorizationStatus, CLLocationManager) -> Unit = { _, _ -> },
) : NSObject(), CLLocationManagerDelegateProtocol {
    override fun locationManager(manager: CLLocationManager, didUpdateLocations: List<*>) {
        val loc = didUpdateLocations.lastOrNull() as? CLLocation
        if (loc == null) {
            onError(HistoryMapLocationError.Other)
            return
        }
        // Reject invalid horizontal accuracy and stale cached fixes that would make the
        // badge jump to an old location before the new GPS fix arrives.
        if (loc.horizontalAccuracy < 0.0 || !loc.horizontalAccuracy.isFinite()) return
        val ageMs = (NSDate().timeIntervalSince1970 - loc.timestamp.timeIntervalSince1970) * 1000.0
        if (ageMs.isFinite() && ageMs > 60_000.0) return
        loc.coordinate.useContents {
            if (latitude.isFinite() && longitude.isFinite() && latitude in -90.0..90.0 && longitude in -180.0..180.0) {
                val course = loc.course.takeIf { it.isFinite() && it >= 0.0 }?.let { ((it % 360.0) + 360.0) % 360.0 }
                onResult(latitude, longitude, course)
            } else {
                onError(HistoryMapLocationError.Other)
            }
        }
    }

    override fun locationManager(manager: CLLocationManager, didUpdateHeading: CLHeading) {
        val raw = didUpdateHeading.trueHeading.takeIf { it >= 0.0 } ?: didUpdateHeading.magneticHeading
        if (raw.isFinite() && raw >= 0.0) onHeading(((raw % 360.0) + 360.0) % 360.0)
    }

    override fun locationManager(manager: CLLocationManager, didFailWithError: NSError) {
        val err = when (didFailWithError.code.toInt()) {
            kCLErrorDenied.toInt() -> HistoryMapLocationError.Permission
            kCLErrorLocationUnknown.toInt() -> HistoryMapLocationError.Timeout
            else -> HistoryMapLocationError.Other
        }
        onError(err)
    }

    override fun locationManagerDidChangeAuthorization(manager: CLLocationManager) {
        onAuthorizationChanged(manager.authorizationStatus, manager)
    }
}

// MARK: - GCJ-02 <-> WGS-84 for CoreLocation, geocoding and navigation API boundaries

private const val GCJ_A = 6378245.0
private const val GCJ_EE = 0.00669342162296594323

private fun outOfChina(lat: Double, lon: Double): Boolean =
    lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271

private fun transformLat(x: Double, y: Double): Double {
    var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
    ret += (20.0 * sin(6.0 * x * PI) + 20.0 * sin(2.0 * x * PI)) * 2.0 / 3.0
    ret += (20.0 * sin(y * PI) + 40.0 * sin(y / 3.0 * PI)) * 2.0 / 3.0
    ret += (160.0 * sin(y / 12.0 * PI) + 320.0 * sin(y * PI / 30.0)) * 2.0 / 3.0
    return ret
}

private fun transformLon(x: Double, y: Double): Double {
    var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
    ret += (20.0 * sin(6.0 * x * PI) + 20.0 * sin(2.0 * x * PI)) * 2.0 / 3.0
    ret += (20.0 * sin(x * PI) + 40.0 * sin(x / 3.0 * PI)) * 2.0 / 3.0
    ret += (150.0 * sin(x / 12.0 * PI) + 300.0 * sin(x / 30.0 * PI)) * 2.0 / 3.0
    return ret
}

private fun wgs84ToGcj02(wgsLat: Double, wgsLon: Double): Pair<Double, Double> {
    if (outOfChina(wgsLat, wgsLon)) return wgsLat to wgsLon
    var dLat = transformLat(wgsLon - 105.0, wgsLat - 35.0)
    var dLon = transformLon(wgsLon - 105.0, wgsLat - 35.0)
    val radLat = wgsLat / 180.0 * PI
    var magic = sin(radLat)
    magic = 1.0 - GCJ_EE * magic * magic
    val sqrtMagic = sqrt(magic)
    dLat = (dLat * 180.0) / ((GCJ_A * (1.0 - GCJ_EE)) / (magic * sqrtMagic) * PI)
    dLon = (dLon * 180.0) / (GCJ_A / sqrtMagic * cos(radLat) * PI)
    return (wgsLat + dLat) to (wgsLon + dLon)
}

/** Invert service GCJ-02 for geocoding/navigation APIs, never for custom map overlays. */
private fun gcj02ToWgs84(gcjLat: Double, gcjLon: Double): Pair<Double, Double> {
    if (outOfChina(gcjLat, gcjLon)) return gcjLat to gcjLon
    var wgsLat = gcjLat
    var wgsLon = gcjLon
    repeat(5) {
        val (mappedLat, mappedLon) = wgs84ToGcj02(wgsLat, wgsLon)
        val latError = mappedLat - gcjLat
        val lonError = mappedLon - gcjLon
        wgsLat -= latError
        wgsLon -= lonError
        if (abs(latError) < 1e-7 && abs(lonError) < 1e-7) return wgsLat to wgsLon
    }
    return wgsLat to wgsLon
}
