@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class, kotlinx.cinterop.BetaInteropApi::class)

package io.github.lswlc33.zeehocoui.platform

import io.github.lswlc33.zeehocoui.data.AppFailure
import io.github.lswlc33.zeehocoui.theme.CouiThemePreferenceKeys
import io.github.lswlc33.zeehocoui.data.AppFeatureIdentity
import io.github.lswlc33.zeehocoui.data.AppRepository
import io.github.lswlc33.zeehocoui.data.text
import io.github.lswlc33.zeehocoui.ui.AndroidDeviceGaugeFormula
import io.github.lswlc33.zeehocoui.ui.meterInductiveGeneration
import io.github.lswlc33.zeehoshared.SharedProtocol
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.withTimeoutOrNull
import platform.CoreBluetooth.CBPeripheral
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.usePinned
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.IO
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.*
import kotlinx.serialization.json.contentOrNull
import platform.CoreLocation.*
import platform.Foundation.*
import platform.UIKit.*
import platform.UniformTypeIdentifiers.UTTypeAudio
import platform.UniformTypeIdentifiers.UTTypeData
import platform.darwin.NSObject
import platform.posix.memcpy
import kotlin.coroutines.resume

public interface IosMeterAppsDelegate {
    public fun wifiAddress(): String?
    public fun sign(seed: NSData, challenge: NSData): NSData?
}

/**
 * Full iOS DeviceHostPort implementation:
 * - Gauge settings & GPS speed (NSUserDefaults + CoreLocation)
 * - BLE transport (CoreBluetooth) for gauge telemetry, controller tuning, external BMS, inductive key
 * - Local-network / Hotspot TCP transport (iOS equivalent for Wi-Fi Direct / P2P) for meter OTA & display controls
 * - Native document picker, URL opener, and UIPasteboard integration
 */
public class IosDeviceHostPort(
    private val repository: AppRepository,
    private val meterApps: IosMeterAppsDelegate?,
    private val presenter: () -> UIViewController?,
) : DeviceHostPort {
    private val externalHost = IosSharedExternalBmsHost(repository)

    /** 供 iOS 宿主常驻监听外接蓝牙保护板（如蚂蚁 BMS）实时读数，同步台账与持久化电池设置。 */
    public val externalState: StateFlow<DeviceExternalSnapshot> get() = externalHost.state

    override fun open(identity: AppFeatureIdentity, route: String): DeviceHostSession =
        IosDeviceHostSession(repository, identity, route, meterApps, presenter, externalHost)

    override fun homeExternal(identity: AppFeatureIdentity): StateFlow<DeviceExternalSnapshot>? {
        if (!repository.featureIdentityCurrent(identity) || identity.vin.isBlank()) return null
        return externalHost.homeFeed(identity)
    }
}

private class IosDeviceHostSession(
    private val repository: AppRepository,
    private val identity: AppFeatureIdentity,
    private val route: String,
    private val meterApps: IosMeterAppsDelegate?,
    private val presenter: () -> UIViewController?,
    private val externalHost: IosSharedExternalBmsHost,
) : DeviceHostSession {
    private val defaults = NSUserDefaults.standardUserDefaults
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val ble = IosBleTransport()
    private var locationManager: CLLocationManager? = null
    private var locationDelegate: GpsSpeedDelegate? = null
    private var pickerSession: BinaryPickerDelegate? = null
    private var closed = false
    private var screenAwakeRequested = false
    private var screenAwakePrevious: Boolean? = null
    private var revisionCounter = 0
    private val gaugeProtocol = SharedProtocol()
    private val gaugeMetrics = LinkedHashMap<String, JsonElement>()
    private var gaugeWaitCommand: Int? = null
    private var gaugeWaitDeferred: CompletableDeferred<JsonObject>? = null
    private var gaugeConnected = false
    private var gaugeDeviceName = ""
    private var gaugeGpsSpeedKph: Double? = null

    private var selectedControllerCharUuid: String? = null
    private var controllerChars: List<IosBleCharacteristicInfo> = emptyList()

    private var discoveredMeters: List<IosMeterEndpoint> = emptyList()
    private var selectedMeterHost: String? = null
    override val defaultFlashPort: Int get() = 10086
    private var selectedMeterPort: Int = IosMeterNetworkClient.DEFAULT_OTA_PORT
    private var selectedMeterName: String = ""
    private var meterRevision = 0
    private var pickedPackageName: String = ""
    private var pickedPackageBytes: ByteArray? = null
    private var firmwareFile: FirmwareFile? = null
    private var packageLocalOnly = false
    private var meterPackageId = 0
    private var pickedAudioName: String = ""
    private var pickedAudioBytes: ByteArray? = null
    private val meterLogs = mutableListOf<String>()

    private val mutable = MutableStateFlow(initialSnapshot())
    override val state: StateFlow<DeviceHostSnapshot> = mutable.asStateFlow()

    init {
        if (route == "external_devices") {
            externalHost.syncVehicleAvailability(identity.vin.isNotBlank())
            scope.launch {
                externalHost.state.collect { extSnap ->
                    mutable.update { it.copy(external = extSnap) }
                }
            }
            scope.launch {
                externalHost.refreshBluetoothStateIfAuthorized()
            }
        }
    }

    private val appObservers = if (route != "gauge" && (route != "app_center" || meterApps == null)) emptyList() else {
        val center = NSNotificationCenter.defaultCenter
        if (route == "app_center" && meterApps != null) {
            scope.launch {
                while (!closed) {
                    val phone = meterApps.wifiAddress().orEmpty()
                    if (state.value.meter.text("wifiPhone") != phone) updateAppNetwork(phone)
                    delay(1_000)
                }
            }
        }
        listOf(UIApplicationWillResignActiveNotification, UIApplicationDidBecomeActiveNotification).map { event ->
            center.addObserverForName(event, null, NSOperationQueue.mainQueue) {
                val foreground = event == UIApplicationDidBecomeActiveNotification
                mutable.update { it.copy(foreground = foreground) }
                if (route == "gauge") applyScreenAwake()
                if (route == "app_center" && meterApps != null) updateAppNetwork(meterApps.wifiAddress().orEmpty())
            }
        }
    }

    private fun updateAppNetwork(phone: String) {
        val address = when (phone.substringBeforeLast('.')) {
            "192.168.0", "192.168.49" -> phone.substringBeforeLast('.') + ".1"
            else -> ""
        }
        val revision = (++meterRevision).toString()
        mutable.update { it.copy(meter = buildJsonObject {
            put("revision", revision)
            put("wifiPhone", phone)
            put("wifiAddress", address.takeIf { it != phone }.orEmpty())
        }) }
    }

    private fun requireWsVehicle() {
        val modes = NSUserDefaults(suiteName = CouiThemePreferenceKeys.STORE)
            .stringForKey(CouiThemePreferenceKeys.WS_VEHICLES).orEmpty().split(',')
        if (closed || route != "app_center" || !state.value.foreground || !repository.featureIdentityCurrent(identity) ||
            identity.vin.isBlank() || repository.featureSha256(identity.vin.encodeToByteArray()) !in modes)
            throw AppFailure("STALE_RESULT")
    }

    override suspend fun pickMeterAppFile(key: Boolean): ByteArray? {
        requireWsVehicle()
        return pickBinaryFile(listOf(UTTypeData), if (key) HK_KEY_LIMIT else HKP_LIMIT)?.second
    }

    override fun openMeterApps(revision: String): MeterAppConnection {
        val delegate = checkNotNull(meterApps)
        val meter = state.value.meter
        val phone = meter.text("wifiPhone")
        val address = meter.text("wifiAddress")
        fun validate() {
            requireWsVehicle()
            if (address.isBlank() || revision != state.value.meter.text("revision") ||
                meter != state.value.meter || delegate.wifiAddress() != phone) throw AppFailure("STALE_RESULT")
        }
        validate()
        return IosMeterNetworkClient.openMeterApps(address, phone, delegate, ::validate)
    }

    private fun initialSnapshot(): DeviceHostSnapshot {
        val formula = defaults.stringForKey(KEY_POWER_FORMULA).orEmpty()
        val maxPower = defaults.integerForKey(KEY_MAX_POWER).toInt().takeIf { it in 1000..30000 } ?: 8000
        val maxInputPower = defaults.integerForKey(KEY_MAX_INPUT_POWER).toInt().takeIf { it in 500..50000 } ?: 4000
        val boostStyle = defaults.stringForKey(KEY_BOOST_STYLE).orEmpty().ifBlank { "warp" }
        val boostThreshold = defaults.integerForKey(KEY_BOOST_THRESHOLD).toInt().takeIf { it in 1000..30000 } ?: 5000
        val gpsMode = defaults.stringForKey(KEY_GPS_MODE).orEmpty().ifBlank { "off" }
        return DeviceHostSnapshot(
            powerFormula = formula,
            maxPowerW = maxPower,
            maxInputPowerW = maxInputPower,
            boostStyle = boostStyle,
            boostThresholdW = boostThreshold,
            useGpsAbove45 = gpsMode != "off",
            gpsMode = gpsMode,
            external = externalHost.state.value.copy(vehicleAvailable = identity.vin.isNotBlank()),
            foreground = route != "gauge" ||
                UIApplication.sharedApplication.applicationState == UIApplicationState.UIApplicationStateActive,
        )
    }

    override fun setScreenAwake(enabled: Boolean) {
        screenAwakeRequested = enabled
        applyScreenAwake()
    }

    private fun applyScreenAwake() {
        val app = UIApplication.sharedApplication
        val shouldHold = route == "gauge" && screenAwakeRequested && state.value.foreground && !closed
        if (shouldHold) {
            if (screenAwakePrevious == null) {
                screenAwakePrevious = app.idleTimerDisabled
                app.idleTimerDisabled = true
            }
        } else {
            screenAwakePrevious?.let { app.idleTimerDisabled = it }
            screenAwakePrevious = null
        }
    }

    override suspend fun perform(command: DeviceHostCommand): DeviceHostResult {
        if (closed) return DeviceHostResult("STALE", false)
        if (!repository.featureIdentityCurrent(identity)) return DeviceHostResult("STALE_RESULT", false)
        return when (command.action) {
            DeviceHostAction.GaugeFormula -> handleGaugeFormula(command.params["formula"].orEmpty())
            DeviceHostAction.GaugeMaxPower -> handleGaugeMaxPower(command.params["watts"].orEmpty())
            DeviceHostAction.GaugeMaxInputPower -> handleGaugeMaxInputPower(command.params["watts"].orEmpty())
            DeviceHostAction.GaugeBoostStyle -> handleGaugeBoostStyle(command.params["style"].orEmpty())
            DeviceHostAction.GaugeBoostThreshold -> handleGaugeBoostThreshold(command.params["watts"].orEmpty())
            DeviceHostAction.GaugeGps -> handleGaugeGps(command.params["mode"].orEmpty())

            DeviceHostAction.GaugeConnect -> handleGaugeConnect(command.params)
            DeviceHostAction.GaugeDisconnect -> {
                resetGaugeSession("disconnected", "")
                DeviceHostResult("DEVICE_SAVED", true)
            }

            DeviceHostAction.ControllerConnect -> handleControllerConnect(command.params)
            DeviceHostAction.ControllerSelect -> handleControllerSelect(command.params["uuid"].orEmpty())
            DeviceHostAction.ControllerWrite -> handleControllerWrite(command.params)

            DeviceHostAction.ExternalScan -> handleExternalScan()
            DeviceHostAction.ExternalStopScan -> handleExternalStopScan()
            DeviceHostAction.ExternalConnect -> handleExternalConnect(command.params)
            DeviceHostAction.ExternalDisconnect -> handleExternalDisconnect()
            DeviceHostAction.ExternalRetry -> handleExternalRetry()
            DeviceHostAction.ExternalForget -> handleExternalForget()
            DeviceHostAction.ExternalPermissionSettings -> openAppSettings()


            DeviceHostAction.InductiveRefresh -> handleInductiveRefresh()
            DeviceHostAction.InductivePair -> handleInductivePair(command.params)

            DeviceHostAction.MeterScan -> handleMeterScan()
            DeviceHostAction.MeterStop -> handleMeterStop()
            DeviceHostAction.MeterConnect -> handleMeterConnect(command.params["id"].orEmpty())
            DeviceHostAction.MeterDetect -> handleMeterDetect()
            DeviceHostAction.MeterPickPackage -> handleMeterPickPackage()
            DeviceHostAction.MeterBluetoothPeers, DeviceHostAction.MeterBluetoothPush -> DeviceHostResult("DEVICE_SPP_UNAVAILABLE")
            DeviceHostAction.MeterFlash -> handleMeterPushOta(command, phoneOta = false)
            DeviceHostAction.MeterPhoneOta -> handleMeterPushOta(command, phoneOta = true)
            DeviceHostAction.MeterActualSpeed -> handleMeterActualSpeed(command.params)
            DeviceHostAction.MeterCardCount -> handleMeterCard(command.params, cardCount = true)
            DeviceHostAction.MeterOpacity -> handleMeterCard(command.params, cardCount = false)
            DeviceHostAction.MeterKey -> handleMeterKey(command.params)
            DeviceHostAction.MeterPickAudio -> handleMeterPickAudio()
            DeviceHostAction.MeterAudio -> handleMeterSendAudio(command.params["slot"].orEmpty())
            DeviceHostAction.MeterCopyLog -> handleMeterCopyLog()
        }
    }

    private fun handleGaugeFormula(raw: String): DeviceHostResult {
        val trimmed = raw.trim().take(AndroidDeviceGaugeFormula.MAX_FORMULA_LENGTH)
        defaults.setObject(trimmed, forKey = KEY_POWER_FORMULA)
        defaults.synchronize()
        mutable.update { it.copy(powerFormula = trimmed) }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun handleGaugeMaxPower(wattsStr: String): DeviceHostResult {
        val watts = wattsStr.trim().toIntOrNull()?.takeIf { it in 1000..30000 }
            ?: return DeviceHostResult("FAILED", false)
        defaults.setInteger(watts.toLong(), forKey = KEY_MAX_POWER)
        defaults.synchronize()
        mutable.update { it.copy(maxPowerW = watts) }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun handleGaugeMaxInputPower(wattsStr: String): DeviceHostResult {
        val watts = wattsStr.trim().toIntOrNull()?.takeIf { it in 500..50000 }
            ?: return DeviceHostResult("FAILED", false)
        defaults.setInteger(watts.toLong(), forKey = KEY_MAX_INPUT_POWER)
        defaults.synchronize()
        mutable.update { it.copy(maxInputPowerW = watts) }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun handleGaugeBoostStyle(style: String): DeviceHostResult {
        val normalized = if (style in setOf("warp", "aurora", "sustained", "off")) style else "warp"
        defaults.setObject(normalized, forKey = KEY_BOOST_STYLE)
        defaults.synchronize()
        mutable.update { it.copy(boostStyle = normalized) }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun handleGaugeBoostThreshold(wattsStr: String): DeviceHostResult {
        val watts = wattsStr.trim().toIntOrNull()?.takeIf { it in 1000..30000 }
            ?: return DeviceHostResult("FAILED", false)
        defaults.setInteger(watts.toLong(), forKey = KEY_BOOST_THRESHOLD)
        defaults.synchronize()
        mutable.update { it.copy(boostThresholdW = watts) }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun handleGaugeGps(mode: String): DeviceHostResult {
        val normalized = if (mode in setOf("off", "above_45", "always")) mode else "off"
        defaults.setObject(normalized, forKey = KEY_GPS_MODE)
        defaults.synchronize()
        if (normalized == "off") {
            stopGpsUpdates()
            mutable.update { it.copy(gpsMode = "off", useGpsAbove45 = false, gpsPermissionDenied = false) }
            return DeviceHostResult("DEVICE_SAVED", true)
        }
        val started = startGpsUpdates()
        mutable.update { it.copy(gpsMode = normalized, useGpsAbove45 = true, gpsPermissionDenied = !started) }
        return if (started) DeviceHostResult("DEVICE_SAVED", true) else DeviceHostResult("PERMISSION_REQUIRED", false)
    }

    private fun startGpsUpdates(): Boolean {
        if (!CLLocationManager.locationServicesEnabled()) return false
        val mgr = locationManager ?: CLLocationManager().also {
            it.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            locationManager = it
        }
        val status = mgr.authorizationStatus
        if (status == kCLAuthorizationStatusDenied || status == kCLAuthorizationStatusRestricted) return false
        val delegate = GpsSpeedDelegate { speedKph ->
            gaugeGpsSpeedKph = speedKph
            if (gaugeConnected || mutable.value.gpsMode == "always") publishGaugeTelemetry()
        }
        locationDelegate = delegate
        mgr.delegate = delegate
        if (status == kCLAuthorizationStatusNotDetermined) mgr.requestWhenInUseAuthorization() else mgr.startUpdatingLocation()
        return true
    }

    private fun stopGpsUpdates() {
        locationManager?.stopUpdatingLocation()
        locationManager?.delegate = null
        locationDelegate = null
    }

    private fun resetGaugeSession(state: String, reason: String) {
        gaugeConnected = false
        gaugeDeviceName = ""
        gaugeMetrics.clear()
        gaugeProtocol.clearStream()
        gaugeWaitCommand = null
        gaugeWaitDeferred?.cancel()
        gaugeWaitDeferred = null
        ble.disconnect()
        mutable.update {
            it.copy(gauge = buildJsonObject {
                put("state", state)
                put("connected", false)
                put("busy", false)
                if (reason.isNotEmpty()) put("reason", reason)
            })
        }
    }

    private fun updateGaugeProgress(state: String, reason: String = "") {
        mutable.update {
            it.copy(gauge = buildJsonObject {
                put("state", state)
                put("connected", false)
                put("busy", true)
                if (reason.isNotEmpty()) put("reason", reason)
            })
        }
    }

    private fun publishGaugeTelemetry() {
        val vehicleSpeed = (gaugeMetrics["speedKph"] as? JsonPrimitive)?.doubleOrNull?.takeIf(Double::isFinite)
        val gpsSpeed = when (mutable.value.gpsMode) {
            "always" -> gaugeGpsSpeedKph
            "above_45" -> gaugeGpsSpeedKph?.takeIf { vehicleSpeed != null && vehicleSpeed >= 45.0 }
            else -> null
        }
        val output = buildJsonObject {
            put("state", if (gaugeConnected) "connected" else "disconnected")
            put("connected", gaugeConnected)
            put("busy", false)
            if (gaugeDeviceName.isNotEmpty()) put("deviceName", gaugeDeviceName)
            gaugeMetrics.forEach { (k, v) -> put(k, v) }
            (gpsSpeed ?: vehicleSpeed)?.let { put("speedKph", it) }
            put("gps", gpsSpeed != null)
        }
        mutable.update { it.copy(gauge = output) }
    }

    private suspend fun loadGaugeBleMaterial(): Triple<String, String, String>? {
        fun extract(obj: JsonObject?): Triple<String, String, String>? {
            if (obj == null) return null
            val mac = obj.text("bluetoothAddress").trim().uppercase()
            val enc = obj["encryptInfo"] as? JsonObject ?: return null
            val key = enc.text("key").trim()
            val encryptValue = enc.text("encryptValue").trim()
            if (key.isEmpty() || encryptValue.length != 128) return null
            return Triple(mac, key, encryptValue)
        }
        extract(repository.state.value.responses["vehicle_home"]?.takeIf { it.ok }?.obj())?.let { return it }
        extract(repository.state.value.responses["vehicle_set_info"]?.takeIf { it.ok }?.obj())?.let { return it }
        val fetchedHome = runCatching { repository.callFeature(identity, "vehicle_home") }.getOrNull()?.takeIf { it.ok }?.obj()
        extract(fetchedHome)?.let { return it }
        val fetchedSetInfo = runCatching { repository.callFeature(identity, "vehicle_set_info") }.getOrNull()?.takeIf { it.ok }?.obj()
        return extract(fetchedSetInfo)
    }

    private fun macToBytes(mac: String): ByteArray? {
        val clean = mac.replace(":", "").replace("-", "").trim()
        if (clean.length != 12) return null
        return hexToBytes(clean)
    }

    private fun containsSubarray(haystack: ByteArray, needle: ByteArray): Boolean {
        if (needle.isEmpty() || haystack.size < needle.size) return false
        for (i in 0..(haystack.size - needle.size)) {
            var ok = true
            for (j in needle.indices) {
                if (haystack[i + j] != needle[j]) { ok = false; break }
            }
            if (ok) return true
        }
        return false
    }

    private fun gaugeMatchScore(dev: IosBleScannedDevice, mac: String): Int {
        var score = 0
        if (dev.serviceUuids.any { it.contains("B354", ignoreCase = true) }) score += 100
        val macBytes = macToBytes(mac)
        if (macBytes != null && dev.manufacturerData.isNotEmpty()) {
            if (containsSubarray(dev.manufacturerData, macBytes) || containsSubarray(dev.manufacturerData, macBytes.reversedArray())) {
                score += 80
            }
        }
        val upperName = dev.name.uppercase().replace(":", "").replace("-", "")
        // AE3 Pro 双蓝牙：优先连接主控认证通道 ZEEHOK1，其次备用 ZEEHOK2
        if (upperName.startsWith("ZEEHOK1")) score += 120
        else if (upperName.startsWith("ZEEHOK2")) score += 90
        val cleanMac = mac.replace(":", "").replace("-", "").uppercase()
        if (cleanMac.length == 12 && (upperName.contains(cleanMac.takeLast(6)) || upperName.contains(cleanMac.takeLast(4)))) {
            score += 60
        }
        val vinSuffix = identity.vin.takeLast(6).uppercase()
        if (vinSuffix.length == 6 && upperName.contains(vinSuffix)) {
            score += 70
        }
        if (upperName.contains("ZEEHO") || upperName.contains("CFMOTO") || upperName.contains("TBOX")) {
            score += 40
        }
        return score
    }

    private fun discoverKnownGaugeCandidates(mac: String): List<CBPeripheral> {
        val ordered = LinkedHashMap<String, CBPeripheral>()
        fun add(p: CBPeripheral) { val key = p.identifier.UUIDString; if (!ordered.containsKey(key)) ordered[key] = p }
        val cleanMac = mac.replace(":", "").replace("-", "").uppercase()
        // 1. Already connected to iOS via BLE1 service — scanning never returns these.
        ble.retrieveConnectedPeripherals(listOf(ZeehoBleUuids.BLE1_SERVICE)).forEach(::add)
        // 2. Previously matched CoreBluetooth peripheral UUID for this VIN.
        val savedUuid = defaults.stringForKey(KEY_GAUGE_PERIPHERAL_PREFIX + identity.vin).orEmpty()
        if (savedUuid.isNotBlank()) {
            ble.retrievePeripheral(savedUuid)?.let(::add)
        }
        // 3. System-bonded HID peripherals whose name explicitly matches this vehicle.
        ble.retrieveConnectedPeripherals(listOf(ZeehoBleUuids.HID_SERVICE)).forEach { p ->
            val n = p.name.orEmpty().uppercase().replace(":", "").replace("-", "")
            val macMatch = cleanMac.length == 12 && (n.contains(cleanMac.takeLast(6)) || n.contains(cleanMac.takeLast(4)))
            if (macMatch || n.contains("ZEEHO") || n.contains("CFMOTO") || n.contains("TBOX")) add(p)
        }
        return ordered.values.toList()
    }

    private suspend fun scanGaugeCandidates(mac: String, excludeIds: Set<String>): List<CBPeripheral> {
        val ordered = LinkedHashMap<String, CBPeripheral>()
        fun add(p: CBPeripheral) {
            val key = p.identifier.UUIDString
            if (key !in excludeIds && !ordered.containsKey(key)) ordered[key] = p
        }
        // 1. Filtered scan for BLE1 service UUID.
        val serviceHits = LinkedHashMap<String, IosBleScannedDevice>()
        val firstHit = CompletableDeferred<Unit>()
        ble.startScan(listOf(ZeehoBleUuids.BLE1_SERVICE)) { dev ->
            if (dev.id !in excludeIds) {
                serviceHits[dev.id] = dev
                if (!firstHit.isCompleted) firstHit.complete(Unit)
            }
        }
        withTimeoutOrNull(2_500L) { firstHit.await() }
        if (serviceHits.isNotEmpty()) delay(400L)
        ble.stopScan()
        serviceHits.values.sortedByDescending { gaugeMatchScore(it, mac) * 1000 + it.rssi }.forEach { add(it.peripheral) }
        if (ordered.isNotEmpty()) return ordered.values.toList()
        // 2. Unfiltered scan matching MAC in manufacturer data or vehicle name.
        val broadHits = LinkedHashMap<String, IosBleScannedDevice>()
        val broadStrong = CompletableDeferred<Unit>()
        ble.startScan(emptyList()) { dev ->
            if (dev.id in excludeIds) return@startScan
            val score = gaugeMatchScore(dev, mac)
            if (score > 0) {
                broadHits[dev.id] = dev
                if (score >= 80 && !broadStrong.isCompleted) broadStrong.complete(Unit)
            }
        }
        withTimeoutOrNull(4_500L) { broadStrong.await() }
        ble.stopScan()
        broadHits.values.sortedByDescending { gaugeMatchScore(it, mac) * 1000 + it.rssi }.forEach { add(it.peripheral) }
        return ordered.values.toList()
    }

    private suspend fun tryConnectGaugeCandidates(candidates: List<CBPeripheral>): Pair<CBPeripheral?, String> {
        var lastError = "connect_failed"
        for (candidate in candidates.take(4)) {
            gaugeProtocol.clearStream()
            gaugeMetrics.clear()
            val chars = ble.connect(
                peripheral = candidate,
                onNotify = { _, bytes -> handleGaugeNotify(bytes) },
                onDisconnect = {
                    resetGaugeSession("disconnected", "gatt_disconnected")
                },
            )
            if (chars == null) {
                lastError = "connect_failed"
                continue
            }
            val hasBle1Write = chars.any {
                ExternalBmsIdentity.normalizeUuid(it.serviceUuid) == ZeehoBleUuids.BLE1_SERVICE &&
                    ExternalBmsIdentity.normalizeUuid(it.uuid) == ZeehoBleUuids.WRITE_CHAR
            }
            val hasBle1Notify = chars.any {
                ExternalBmsIdentity.normalizeUuid(it.serviceUuid) == ZeehoBleUuids.BLE1_SERVICE &&
                    ExternalBmsIdentity.normalizeUuid(it.uuid) == ZeehoBleUuids.NOTIFY_CHAR
            }
            if (hasBle1Write && hasBle1Notify) return candidate to ""
            lastError = "service_missing"
            ble.disconnect()
        }
        return null to lastError
    }
    private fun handleGaugeNotify(bytes: ByteArray) {
        if (bytes.isEmpty() || closed) return
        val nowMs = (NSDate().timeIntervalSince1970 * 1000.0).toLong().coerceAtLeast(0L)
        val decodedText = gaugeProtocol.feedFramesJSON(bytes.toHex(), nowMs)
        val parsed = runCatching { Json.parseToJsonElement(decodedText).jsonObject }.getOrNull() ?: return
        val frames = parsed["frames"] as? JsonArray ?: return
        var telemetryUpdated = false
        for (element in frames) {
            val frame = element as? JsonObject ?: continue
            val cmd = frame["command"]?.jsonPrimitive?.intOrNull ?: continue
            val waiterCmd = gaugeWaitCommand
            val waiter = gaugeWaitDeferred
            if (waiter != null && waiterCmd != null && (cmd == waiterCmd || (waiterCmd == BLE1_DEFAULT_RESULT && cmd == BLE1_DASH_RESULT))) {
                gaugeWaitCommand = null
                gaugeWaitDeferred = null
                waiter.complete(frame)
            }
            if (cmd == BLE1_DASH_RESULT || cmd == BLE1_PERIOD_RESULT) {
                val telemetry = frame["telemetry"] as? JsonObject
                if (telemetry != null) {
                    telemetry.forEach { (k, v) -> gaugeMetrics[k] = v }
                    if (cmd == BLE1_DASH_RESULT) {
                        val rawFields = (frame["rawFields"] as? JsonArray)?.mapNotNull { it as? JsonObject }.orEmpty()
                        val present = rawFields.mapNotNull { it["field"]?.jsonPrimitive?.intOrNull }.toSet()
                        if (present.size == rawFields.size && (2..4).all { it in present }) {
                            if (5 !in present) gaugeMetrics["modeRaw"] = JsonPrimitive(0)
                            if (6 !in present) gaugeMetrics["lightRaw"] = JsonPrimitive(0)
                        }
                    }
                    telemetryUpdated = true
                }
            }
        }
        if (telemetryUpdated && gaugeConnected) publishGaugeTelemetry()
    }

    private suspend fun sendGaugeCommand(
        command: Int,
        payloadHex: String,
        expectCommand: Int,
        timeoutMs: Long,
        serviceUuid: String = ZeehoBleUuids.BLE1_SERVICE,
    ): Pair<JsonObject?, String> {
        val frameHex = gaugeProtocol.encodeFrameHex(command, payloadHex)
        if (frameHex.startsWith("error:")) return null to "encode_failed"
        val frameBytes = hexToBytes(frameHex) ?: return null to "encode_failed"
        val deferred = CompletableDeferred<JsonObject>()
        gaugeWaitCommand = expectCommand
        gaugeWaitDeferred = deferred
        val written = ble.write(
            characteristicUuid = ZeehoBleUuids.WRITE_CHAR,
            payload = frameBytes,
            withResponse = true,
            serviceUuid = serviceUuid,
            allowFallbackWriteType = true,
        )
        if (!written) {
            if (gaugeWaitDeferred === deferred) { gaugeWaitCommand = null; gaugeWaitDeferred = null }
            val detail = buildString {
                append("write_failed")
                if (ble.lastWriteError.isNotBlank()) append("(").append(ble.lastWriteError).append(")")
                if (ble.lastWriteInfo.isNotBlank()) append("[").append(ble.lastWriteInfo).append("]")
            }
            return null to detail
        }
        val reply = withTimeoutOrNull(timeoutMs) { deferred.await() }
        if (gaugeWaitDeferred === deferred) { gaugeWaitCommand = null; gaugeWaitDeferred = null }
        return if (reply != null) reply to "" else null to "auth_timeout"
    }

    /// 复用已验证的 AE3 Pro 四步挑战认证（兼容 BLE1 B354 与 BLE2 B555）：0x5A(64B) → 0x5B → 0x5C(8B PIN) → 0x5D(空载荷/0 判通过)
    private suspend fun authenticateBle1(
        aesKey: String,
        encryptValueHex: String,
        serviceUuid: String = ZeehoBleUuids.BLE1_SERVICE,
    ): Pair<Boolean, String> {
        if (!ble.enableNotifyAndWait(ZeehoBleUuids.NOTIFY_CHAR, serviceUuid = serviceUuid)) {
            return false to "notify_failed"
        }
        // 等待车机 B357 CCCD 订阅状态稳定后再写 0x5A 认证帧
        delay(120L)
        val authPayloadHex = "0a40" + encryptValueHex.lowercase()
        val (challengeFrame, challengeErr) = sendGaugeCommand(BLE1_AUTH, authPayloadHex, BLE1_CHALLENGE, 10_000L, serviceUuid)
        if (challengeFrame == null) {
            return false to challengeErr.ifBlank { "auth_timeout" }
        }
        val challengeRawFields = (challengeFrame["rawFields"] as? JsonArray)?.mapNotNull { it as? JsonObject }.orEmpty()
        val challengeBytesHex = challengeRawFields.firstOrNull {
            it["field"]?.jsonPrimitive?.intOrNull == 1 && it["wire"]?.jsonPrimitive?.intOrNull == 2
        }?.get("bytesHex")?.jsonPrimitive?.contentOrNull.orEmpty()
        // 兼容 AE3 Pro 的 ASCII Hex 密文串与部分固件的原始 16B 二进制密文
        val asciiText = hexToBytes(challengeBytesHex)?.decodeToString()?.trim().orEmpty()
        val cipherHexForCodec = when {
            asciiText.length >= 32 && asciiText.length % 32 == 0 && asciiText.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' } -> asciiText
            challengeBytesHex.length >= 32 && challengeBytesHex.length % 32 == 0 -> challengeBytesHex
            else -> ""
        }
        val responsePayloadHex = if (cipherHexForCodec.isNotEmpty()) {
            gaugeProtocol.challengeResponseHex(cipherHexForCodec, aesKey)
        } else {
            "error:challenge_invalid"
        }
        if (responsePayloadHex.startsWith("error:")) {
            return false to "challenge_invalid"
        }
        val (authResultFrame, authErr) = sendGaugeCommand(BLE1_RESPONSE, responsePayloadHex, BLE1_AUTH_RESULT, 10_000L, serviceUuid)
        if (authResultFrame == null) {
            return false to authErr.ifBlank { "auth_timeout" }
        }
        val resultRawFields = (authResultFrame["rawFields"] as? JsonArray)?.mapNotNull { it as? JsonObject }.orEmpty()
        val statusField = resultRawFields.firstOrNull {
            it["field"]?.jsonPrimitive?.intOrNull == 1 && it["wire"]?.jsonPrimitive?.intOrNull == 0
        }
        // 核心修复：Proto3 省略默认值 0，AE3 Pro 认证通过时 0x5D 载荷为空（无 field 1），必须判为 0L 而非 -1L！
        val authStatus = statusField?.get("numericBits")?.jsonPrimitive?.longOrNull ?: 0L
        if (authStatus != 0L) {
            return false to "ble_auth_rejected_status_$authStatus"
        }
        return true to ""
    }

    private suspend fun handleGaugeConnect(params: Map<String, String>): DeviceHostResult {
        val silent = params["silent"] == "true"
        if (!ble.isAuthorized()) {
            ble.requestAuthorizationIfNeeded(!silent)
            resetGaugeSession("error", "PERMISSION_REQUIRED")
            return DeviceHostResult("PERMISSION_REQUIRED", false)
        }
        if (!ble.waitForPoweredOn()) {
            resetGaugeSession("error", "BLUETOOTH_REQUIRED")
            return DeviceHostResult("BLUETOOTH_REQUIRED", false)
        }
        updateGaugeProgress("connecting", "loading_material")
        val material = loadGaugeBleMaterial() ?: run {
            resetGaugeSession("error", "missing_bluetooth_material")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        val (bleMac, aesKey, encryptValueHex) = material
        updateGaugeProgress("connecting", "scanning")
        val known = discoverKnownGaugeCandidates(bleMac)
        val triedIds = known.map { it.identifier.UUIDString }.toSet()
        val scanned = if (known.size >= 2) emptyList() else scanGaugeCandidates(bleMac, triedIds)
        val allCandidates = (known + scanned).distinctBy { it.identifier.UUIDString }
        if (allCandidates.isEmpty()) {
            defaults.removeObjectForKey(KEY_GAUGE_PERIPHERAL_PREFIX + identity.vin)
            resetGaugeSession("error", "no_devices")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }

        var authenticatedPeripheral: CBPeripheral? = null
        var lastError = "connect_failed"
        for (candidate in allCandidates.take(4)) {
            updateGaugeProgress("connecting", "connecting")
            val (matched, connErr) = tryConnectGaugeCandidates(listOf(candidate))
            if (matched == null) {
                lastError = connErr
                continue
            }
            updateGaugeProgress("authenticating", "authenticating")
            val (authOk, authErr) = authenticateBle1(aesKey, encryptValueHex)
            if (authOk) {
                authenticatedPeripheral = matched
                break
            }
            lastError = authErr
            ble.disconnect()
        }

        val matched = authenticatedPeripheral ?: run {
            defaults.removeObjectForKey(KEY_GAUGE_PERIPHERAL_PREFIX + identity.vin)
            resetGaugeSession("error", lastError)
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        defaults.setObject(matched.identifier.UUIDString, forKey = KEY_GAUGE_PERIPHERAL_PREFIX + identity.vin)
        defaults.synchronize()
        // Start Dash (114 -> F2/F3) and Periodic (124 -> FC/FD) telemetry streams.
        updateGaugeProgress("subscribing", "subscribing")
        sendGaugeCommand(BLE1_VIRTUAL, "0801", BLE1_DEFAULT_RESULT, 4_000L)
        sendGaugeCommand(BLE1_PERIOD, "0801", BLE1_PERIOD_ACK, 4_000L)
        gaugeConnected = true
        gaugeDeviceName = matched.name.orEmpty()
        if (mutable.value.gpsMode != "off") startGpsUpdates()
        publishGaugeTelemetry()
        return DeviceHostResult("DEVICE_SAVED", true)
    }
    private suspend fun handleControllerConnect(params: Map<String, String>): DeviceHostResult {
        val automatic = params["automatic"] == "true"
        if (!ble.isAuthorized()) {
            ble.requestAuthorizationIfNeeded(!automatic)
            updateController("error", "permission_required")
            return DeviceHostResult("PERMISSION_REQUIRED", false)
        }
        if (!ble.waitForPoweredOn()) {
            updateController("error", "bluetooth_disabled")
            return DeviceHostResult("BLUETOOTH_REQUIRED", false)
        }
        updateController("scanning", "")
        var found: IosBleScannedDevice? = null
        ble.startScan(emptyList()) { dev ->
            val n = dev.name.uppercase()
            if (found == null && (n.contains("ZEEHO") || n.contains("CFMOTO") || n.contains("CTRL") || dev.serviceUuids.any { it.contains("B354", true) || it.contains("FFE0", true) })) {
                found = dev
            }
        }
        delay(3_000L)
        ble.stopScan()
        val target = found ?: ble.scannedDevices().firstOrNull() ?: run {
            updateController("error", "no_devices")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        updateController("connecting", "", name = target.name)
        val chars = ble.connect(target.peripheral) ?: run {
            updateController("error", "connect_failed", name = target.name)
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        controllerChars = chars.filter { it.writable }
        revisionCounter += 1
        val rev = "ios-ctrl-" + revisionCounter
        if (controllerChars.size == 1) {
            selectedControllerCharUuid = controllerChars.first().uuid
            mutable.update {
                it.copy(controllerRevision = rev, controller = buildJsonObject {
                    put("state", "ready"); put("name", target.name); put("uuid", selectedControllerCharUuid.orEmpty())
                })
            }
            return DeviceHostResult("DEVICE_SAVED", true)
        }
        if (controllerChars.isEmpty()) {
            updateController("error", "discover_failed", name = target.name)
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        mutable.update {
            it.copy(controllerRevision = rev, controller = buildJsonObject {
                put("state", "error"); put("reason", "selection_required"); put("name", target.name)
                put("characteristics", buildJsonArray {
                    controllerChars.forEach { ch -> add(buildJsonObject { put("uuid", ch.uuid); put("service", ch.serviceUuid) }) }
                })
            })
        }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun handleControllerSelect(uuid: String): DeviceHostResult {
        if (uuid.isBlank() || controllerChars.none { it.uuid.equals(uuid, ignoreCase = true) }) return DeviceHostResult("FAILED", false)
        selectedControllerCharUuid = uuid
        revisionCounter += 1
        mutable.update { snap ->
            snap.copy(controllerRevision = "ios-ctrl-" + revisionCounter, controller = buildJsonObject {
                put("state", "ready")
                put("name", snap.controller["name"]?.jsonPrimitive?.contentOrNull.orEmpty())
                put("uuid", uuid)
            })
        }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun handleControllerWrite(params: Map<String, String>): DeviceHostResult {
        val uuid = selectedControllerCharUuid ?: return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        val expectedRev = params["revision"].orEmpty()
        if (expectedRev.isNotBlank() && expectedRev != mutable.value.controllerRevision) return DeviceHostResult("STALE_RESULT", false)
        val voltageIdx = params["voltage"]?.toIntOrNull()?.coerceIn(0, 2) ?: 2
        val currentIdx = params["current"]?.toIntOrNull()?.coerceIn(0, 8) ?: 8
        updateController("writing", "")
        val currentValues = intArrayOf(1, 2, 3, 4, 5, 6, 7, 8, 15)
        val payload = ByteArray(13)
        byteArrayOf(0x6A, 0xA5.toByte(), 0x00, 0x70, 0x57, 0x45, 0x77, 0x76, 0x65, 0x6E).copyInto(payload)
        payload[10] = (voltageIdx + 1).toByte()
        payload[11] = currentValues[currentIdx].toByte()
        payload[12] = 0x39
        val ok = ble.write(uuid, payload, withResponse = true)
        if (!ok) {
            updateController("error", "write_failed")
            return DeviceHostResult("FAILED", false)
        }
        updateController("done", "")
        return DeviceHostResult("CONTROLLER_SENT", true)
    }

    private fun updateController(stateName: String, reason: String, name: String? = null) {
        mutable.update { snap ->
            val prevName = name ?: snap.controller["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
            snap.copy(controller = buildJsonObject {
                put("state", stateName)
                if (reason.isNotBlank()) put("reason", reason)
                if (prevName.isNotBlank()) put("name", prevName)
            })
        }
    }

    private suspend fun handleExternalScan(): DeviceHostResult = externalHost.scan()

    private fun handleExternalStopScan(): DeviceHostResult = externalHost.stopScan()

    private suspend fun handleExternalRetry(): DeviceHostResult = externalHost.retry()

    private suspend fun handleExternalConnect(params: Map<String, String>): DeviceHostResult = externalHost.connect(params)

    private fun handleExternalDisconnect(): DeviceHostResult = externalHost.disconnect()

    private fun handleExternalForget(): DeviceHostResult = externalHost.forget()

    private fun openAppSettings(): DeviceHostResult {
        val url = NSURL.URLWithString(UIApplicationOpenSettingsURLString) ?: return DeviceHostResult("FAILED", false)
        UIApplication.sharedApplication.openURL(url, options = emptyMap<Any?, Any?>(), completionHandler = null)
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun stableInductivePhoneIdHex(): String {
        val saved = defaults.stringForKey(KEY_INDUCTIVE_PHONE_ID).orEmpty().trim().lowercase()
        if (saved.length == 16 && saved.all { it in '0'..'9' || it in 'a'..'f' }) return saved
        val generated = NSUUID().UUIDString.replace("-", "").lowercase().take(16).padEnd(16, '0')
        defaults.setObject(generated, forKey = KEY_INDUCTIVE_PHONE_ID)
        defaults.synchronize()
        return generated
    }

    private fun updateInductiveJson(
        stateName: String,
        reason: String = "",
        busy: Boolean = false,
        stepDetail: String = "",
        generation: Int = 3,
        ownerVerified: Boolean = true,
        canPair: Boolean = true,
        ble1: String = "",
        ble2: String = "",
        bluetoothEnabled: Boolean = true,
        permissionGranted: Boolean = true,
        operationId: Long? = null,
        events: JsonArray? = null,
    ) {
        mutable.update { snap ->
            snap.copy(inductive = buildJsonObject {
                put("state", stateName)
                if (reason.isNotBlank()) put("reason", reason)
                put("busy", busy)
                if (stepDetail.isNotBlank()) put("stepDetail", stepDetail)
                put("generation", generation)
                put("ownerVerified", ownerVerified)
                put("canPair", canPair)
                put("bluetoothEnabled", bluetoothEnabled)
                put("permissionGranted", permissionGranted)
                if (ble1.isNotBlank()) put("ble1", ble1)
                if (ble2.isNotBlank()) put("ble2", ble2)
                if (operationId != null) put("operationId", operationId)
                if (events != null) put("events", events)
            })
        }
    }

    private suspend fun handleInductiveRefresh(): DeviceHostResult {
        val authorized = ble.isAuthorized()
        if (!authorized) ble.requestAuthorizationIfNeeded(false)
        val powered = if (authorized) ble.waitForPoweredOn(1_500L) else false
        val st = repository.state.value
        val vehicleRaw = st.vehicle?.raw
        var home = st.responses["vehicle_home"]?.takeIf { it.ok }?.obj()
        if (home == null && identity.vin.isNotBlank()) {
            home = runCatching { repository.callFeature(identity, "vehicle_home") }.getOrNull()?.takeIf { it.ok }?.obj()
        }
        val setInfo = st.responses["vehicle_set_info"]?.takeIf { it.ok }?.obj()
        val detectedGen = meterInductiveGeneration(home, vehicleRaw).let { g ->
            if (g > 0) g else meterInductiveGeneration(setInfo, vehicleRaw)
        }
        val effectiveGen = if (detectedGen > 0) detectedGen else 3
        val ownerVerified = identity.vin.isNotBlank() && st.vehicle?.shared == false
        val ble1 = home?.text("bluetoothAddress").orEmpty()
            .ifBlank { vehicleRaw?.text("bluetoothAddress", "bleMac").orEmpty() }
        val ble2 = home?.text("hmiBluetoothAddress").orEmpty()
            .ifBlank { vehicleRaw?.text("hmiBluetoothAddress").orEmpty() }
        val material = loadGaugeBleMaterial()
        val canPair = authorized && powered && ownerVerified && material != null
        val detail = when {
            !authorized -> "请先授予本应用蓝牙权限"
            !powered -> "请先开启手机蓝牙"
            !ownerVerified -> "仅车主本人可登记感应蓝牙钥匙"
            material == null -> "未获取到车端 encryptInfo 密钥，请回首页下拉刷新车况"
            else -> "云端认证密钥已就绪（本机身份 ${stableInductivePhoneIdHex().take(8)}…），可一键开始 6 步双蓝牙配对（BLE1 + BLE2 + 系统配对弹窗）"
        }
        updateInductiveJson(
            stateName = if (authorized && powered) "ready" else "unavailable",
            reason = if (!authorized) "permission_required" else if (!powered) "bluetooth_disabled" else "",
            busy = false,
            stepDetail = detail,
            generation = effectiveGen,
            ownerVerified = ownerVerified,
            canPair = canPair,
            ble1 = ble1,
            ble2 = ble2,
            bluetoothEnabled = powered,
            permissionGranted = authorized,
        )
        return when {
            !authorized -> DeviceHostResult("PERMISSION_REQUIRED", false)
            !powered -> DeviceHostResult("BLUETOOTH_REQUIRED", false)
            else -> DeviceHostResult("DEVICE_SAVED", true)
        }
    }

    /**
     * 查找感应解锁 3.0 双蓝牙（BLE1 T-Box / ZEEHOK1 与 BLE2 HMI 仪表 / ZEEHOK2）候选外设池。
     * 同时融合系统已连接外设（B354 / B555 / HID 1812）、历史 UUID 与最长 4.5s 全量广播扫描，
     * 避免找到第一路就提前停扫导致漏掉 ZEEHOK2。
     */
    private suspend fun discoverDualInductiveCandidates(
        ble1Mac: String,
        ble2Mac: String,
        needBle2: Boolean,
    ): Pair<List<CBPeripheral>, List<CBPeripheral>> {
        val ble1Pool = LinkedHashMap<String, CBPeripheral>()
        val ble2Pool = LinkedHashMap<String, CBPeripheral>()
        val vinSuffix = identity.vin.takeLast(6).uppercase()
        val clean1 = ble1Mac.replace(":", "").replace("-", "").uppercase()
        val clean2 = ble2Mac.replace(":", "").replace("-", "").uppercase()
        val mac1Bytes = macToBytes(ble1Mac)
        val mac2Bytes = macToBytes(ble2Mac)

        fun classifyRole(name: String, serviceUuids: List<String>, mfgData: ByteArray): Int {
            val upper = name.uppercase().replace(":", "").replace("-", "")
            if (upper.startsWith("ZEEHOK2") || upper.contains("HMI")) return 2
            if (upper.startsWith("ZEEHOK1")) return 1
            if (mac2Bytes != null && mfgData.isNotEmpty() &&
                (containsSubarray(mfgData, mac2Bytes) || containsSubarray(mfgData, mac2Bytes.reversedArray()))) return 2
            if (mac1Bytes != null && mfgData.isNotEmpty() &&
                (containsSubarray(mfgData, mac1Bytes) || containsSubarray(mfgData, mac1Bytes.reversedArray()))) return 1
            if (clean2.length == 12 && (upper.contains(clean2.takeLast(6)) || upper.contains(clean2.takeLast(4)))) return 2
            if (clean1.length == 12 && (upper.contains(clean1.takeLast(6)) || upper.contains(clean1.takeLast(4)))) return 1
            val hasB555 = serviceUuids.any { it.contains("B555", ignoreCase = true) }
            val hasB354 = serviceUuids.any { it.contains("B354", ignoreCase = true) }
            if (hasB555 && !hasB354) return 2
            if (hasB354 || (vinSuffix.length == 6 && upper.contains(vinSuffix)) ||
                upper.contains("ZEEHO") || upper.contains("CFMOTO") || upper.contains("TBOX")) return 1
            return 0
        }

        fun addCandidate(p: CBPeripheral, role: Int) {
            val id = p.identifier.UUIDString
            if (role == 2) {
                if (!ble2Pool.containsKey(id)) ble2Pool[id] = p
            } else if (role == 1) {
                if (!ble1Pool.containsKey(id)) ble1Pool[id] = p
            }
        }

        // 1. 优先复用系统已连外设（已 HID 绑定的设备不会再广播，必须通过 retrieveConnectedPeripherals 找回）
        ble.retrieveConnectedPeripherals(listOf(ZeehoBleUuids.BLE1_SERVICE)).forEach { p ->
            val r = classifyRole(p.name.orEmpty(), listOf(ZeehoBleUuids.BLE1_SERVICE), ByteArray(0))
            addCandidate(p, if (r == 2) 2 else 1)
        }
        ble.retrieveConnectedPeripherals(listOf(ZeehoBleUuids.BLE2_SOUND_SERVICE)).forEach { p ->
            val r = classifyRole(p.name.orEmpty(), listOf(ZeehoBleUuids.BLE2_SOUND_SERVICE), ByteArray(0))
            addCandidate(p, if (r == 1) 1 else 2)
        }
        ble.retrieveConnectedPeripherals(listOf(ZeehoBleUuids.HID_SERVICE)).forEach { p ->
            val r = classifyRole(p.name.orEmpty(), listOf(ZeehoBleUuids.HID_SERVICE), ByteArray(0))
            if (r == 1 || r == 2) addCandidate(p, r)
        }
        defaults.stringForKey(KEY_GAUGE_PERIPHERAL_PREFIX + identity.vin).orEmpty().takeIf { it.isNotBlank() }?.let { id ->
            ble.retrievePeripheral(id)?.let { addCandidate(it, 1) }
        }
        defaults.stringForKey(KEY_BLE2_PERIPHERAL_PREFIX + identity.vin).orEmpty().takeIf { it.isNotBlank() }?.let { id ->
            ble.retrievePeripheral(id)?.let { addCandidate(it, 2) }
        }

        // 2. 全量扫描收集广播中的 ZEEHOK1 与 ZEEHOK2（等待两路都命中或 4.5s 超时）
        val scanned1 = LinkedHashMap<String, IosBleScannedDevice>()
        val scanned2 = LinkedHashMap<String, IosBleScannedDevice>()
        val bothFound = CompletableDeferred<Unit>()
        ble.startScan(emptyList()) { dev ->
            val role = classifyRole(dev.name, dev.serviceUuids, dev.manufacturerData)
            if (role == 1) scanned1[dev.id] = dev
            else if (role == 2) scanned2[dev.id] = dev
            val done1 = ble1Pool.isNotEmpty() || scanned1.isNotEmpty()
            val done2 = !needBle2 || ble2Pool.isNotEmpty() || scanned2.isNotEmpty()
            if (done1 && done2 && !bothFound.isCompleted) bothFound.complete(Unit)
        }
        withTimeoutOrNull(4_500L) { bothFound.await() }
        if (scanned1.isNotEmpty() || scanned2.isNotEmpty()) delay(350L)
        ble.stopScan()

        scanned1.values.sortedByDescending { gaugeMatchScore(it, ble1Mac) * 1000 + it.rssi }
            .forEach { addCandidate(it.peripheral, 1) }
        scanned2.values.sortedByDescending { gaugeMatchScore(it, ble2Mac) * 1000 + it.rssi }
            .forEach { addCandidate(it.peripheral, 2) }

        return ble1Pool.values.toList() to ble2Pool.values.toList()
    }

    private fun resolveZeehoControlService(chars: List<IosBleCharacteristicInfo>): String? {
        fun hasPair(serviceUuid: String): Boolean {
            val hasW = chars.any {
                ExternalBmsIdentity.normalizeUuid(it.serviceUuid) == serviceUuid &&
                    ExternalBmsIdentity.normalizeUuid(it.uuid) == ZeehoBleUuids.WRITE_CHAR
            }
            val hasN = chars.any {
                ExternalBmsIdentity.normalizeUuid(it.serviceUuid) == serviceUuid &&
                    ExternalBmsIdentity.normalizeUuid(it.uuid) == ZeehoBleUuids.NOTIFY_CHAR
            }
            return hasW && hasN
        }
        return listOf(ZeehoBleUuids.BLE1_SERVICE, ZeehoBleUuids.BLE2_SOUND_SERVICE).firstOrNull(::hasPair)
    }

    private suspend fun queryPairStatusOnConnected(
        role: Int,
        phoneIdHex: String,
        serviceUuid: String,
    ): Pair<Int?, String> {
        val payloadHex = "080${role.coerceIn(1, 2)}1208" + phoneIdHex.lowercase()
        val (reply, err) = sendGaugeCommand(BLE1_PAIR_QUERY, payloadHex, BLE1_PAIR_QUERY_ACK, 5_000L, serviceUuid)
        if (reply == null) return null to err.ifBlank { "query_timeout" }
        val rawFields = (reply["rawFields"] as? JsonArray)?.mapNotNull { it as? JsonObject }.orEmpty()
        val retRole = rawFields.firstOrNull {
            it["field"]?.jsonPrimitive?.intOrNull == 1 && it["wire"]?.jsonPrimitive?.intOrNull == 0
        }?.get("numericBits")?.jsonPrimitive?.intOrNull
        val resultField = rawFields.firstOrNull {
            it["field"]?.jsonPrimitive?.intOrNull == 2 && it["wire"]?.jsonPrimitive?.intOrNull == 0
        }?.get("numericBits")?.jsonPrimitive?.intOrNull
        val code = when {
            resultField != null -> resultField
            retRole == role -> 0 // Proto3 省略默认值 0（已登记）
            else -> -1
        }
        return code to (if (code == 0) "confirmed" else if (code == 1) "not_registered" else "code_$code")
    }

    /**
     * 完整 AE3 Pro 双蓝牙感应钥匙 3.0 六步配对流程：
     * 1) 确保云端感应总开关已开启（airLock/setting openStatus=1）并同步搜出 BLE1(ZEEHOK1) 与 BLE2(ZEEHOK2)；
     * 2) BLE1(ZEEHOK1)：0x5A→0x5D 加密认证 → 0x77 写入 8B phoneId → 可选 0x78 切 HID → 读写 0x1812 触发 iOS 系统「蓝牙配对请求」弹窗（交换 LTK）→ 0x7F 核验；
     * 3) BLE2(ZEEHOK2 / HMI 仪表)：断开 BLE1 后连接 BLE2（自动兼容 B354 / B555 / 纯 HID 1812）→ 若有控制服务则认证+0x77+0x78 → 读写 0x1812 触发第二路 iOS 系统蓝牙配对弹窗 → 0x7F 核验；
     * 4) 云端 POST app/inductiveUnlock/airLock/save（inductiveUnlockType = 3.0 / 2.0）写入白名单；
     * 5) 汇总双蓝牙认证/绑定/系统 HID LTK/0x7F 核验实情并展示清晰引导。
     */
    private suspend fun handleInductivePair(params: Map<String, String>): DeviceHostResult {
        if (!ble.isAuthorized()) {
            ble.requestAuthorizationIfNeeded(true)
            return DeviceHostResult("PERMISSION_REQUIRED", false)
        }
        if (!ble.waitForPoweredOn()) return DeviceHostResult("BLUETOOTH_REQUIRED", false)
        val st = repository.state.value
        val vehicleRaw = st.vehicle?.raw
        val home = st.responses["vehicle_home"]?.takeIf { it.ok }?.obj()
        val ble1 = home?.text("bluetoothAddress").orEmpty()
            .ifBlank { vehicleRaw?.text("bluetoothAddress", "bleMac").orEmpty() }
        val ble2 = home?.text("hmiBluetoothAddress").orEmpty()
            .ifBlank { vehicleRaw?.text("hmiBluetoothAddress").orEmpty() }
        val cloudAlreadyHid = home?.text("broadcastType") == "1"
        val targetGen = params["generation"]?.toIntOrNull()
            ?: meterInductiveGeneration(home, vehicleRaw).takeIf { it in 1..3 }
            ?: 3
        val needDualBle = targetGen == 3 || ble2.isNotBlank()
        val opId = (NSDate().timeIntervalSince1970 * 1000.0).toLong()
        val runId = "ios-ind-$opId"
        val phoneIdHex = stableInductivePhoneIdHex()

        fun step(stateName: String, reason: String = "", busy: Boolean = true, detail: String, acceptedEvent: Boolean = false) {
            val evs = if (acceptedEvent) buildJsonArray {
                add(buildJsonObject {
                    put("event", "pair_request_started"); put("runid", runId)
                    put("detail", buildJsonObject { put("operationId", opId); put("accepted", true) })
                })
            } else null
            updateInductiveJson(
                stateName = stateName,
                reason = reason,
                busy = busy,
                stepDetail = detail,
                generation = targetGen,
                ownerVerified = true,
                canPair = !busy,
                ble1 = ble1,
                ble2 = ble2,
                bluetoothEnabled = true,
                permissionGranted = true,
                operationId = opId,
                events = evs,
            )
        }

        step("connecting", detail = "步骤 1/6：加载云端密钥、开启感应总开关并同时搜索 BLE1(ZEEHOK1) 与 BLE2(ZEEHOK2)…")
        val material = loadGaugeBleMaterial() ?: run {
            step("error", reason = "missing_bluetooth_material", busy = false, detail = "缺少云端 encryptInfo 密钥，请先回首页下拉刷新")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        val (bleMac, aesKey, encryptValueHex) = material

        // 先确保云端车辆级感应总开关已开（airLock/setting openStatus=1），字段与官方 InductiveKeyCloud 保持一致
        val settingOk = runCatching {
            val body = buildJsonObject {
                put("inductiveUnlockType", "")
                put("openStatus", 1)
                put("uniqueIdentify", "")
                put("vinNo", identity.vin)
            }
            val ticket = repository.prepareFeatureWrite(identity, "inductive_unlock_setting", body = body)
            repository.confirmFeatureWrite(ticket.id).ok
        }.getOrDefault(false)
        IosAppLog.event("inductive-3", "AE3 Pro 双蓝牙", "cloud_setting_on=$settingOk dual=$needDualBle cloudHid=$cloudAlreadyHid")

        val (ble1Candidates, initialBle2Candidates) = discoverDualInductiveCandidates(
            ble1Mac = ble1.ifBlank { bleMac },
            ble2Mac = ble2,
            needBle2 = needDualBle,
        )
        IosAppLog.event(
            "inductive-3",
            "AE3 Pro 双蓝牙",
            "scan_done ble1=${ble1Candidates.size}(${ble1Candidates.joinToString(",") { it.name.orEmpty().take(18) }}) ble2=${initialBle2Candidates.size}(${initialBle2Candidates.joinToString(",") { it.name.orEmpty().take(18) }})",
        )
        val combinedBle1 = (ble1Candidates + initialBle2Candidates).distinctBy { it.identifier.UUIDString }
        if (combinedBle1.isEmpty()) {
            step("error", reason = "no_devices", busy = false, detail = "未发现车机蓝牙（ZEEHOK1 / ZEEHOK2），请靠近车辆并唤醒仪表后重试")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }

        // ========== 步骤 2/6：BLE1 (ZEEHOK1 / T-Box) 认证 + 0x77 + 系统 HID 弹窗配对 + 0x7F 核验 ==========
        var ble1Peripheral: CBPeripheral? = null
        var ble1Name = ""
        var ble1ControlSvc = ZeehoBleUuids.BLE1_SERVICE
        var lastErr = "connect_failed"
        for ((idx, cand) in combinedBle1.take(4).withIndex()) {
            val cname = cand.name?.takeIf { it.isNotBlank() } ?: "ZEEHO-${cand.identifier.UUIDString.take(6)}"
            step("connecting", detail = "步骤 2/6：正在连接 BLE1 $cname（候选 ${idx + 1}/${minOf(4, combinedBle1.size)}）…")
            gaugeProtocol.clearStream()
            val chars = ble.connect(
                peripheral = cand,
                onNotify = { _, bytes -> handleGaugeNotify(bytes) },
                onDisconnect = {},
            )
            if (chars == null) {
                lastErr = "connect_failed"
                continue
            }
            val svc = resolveZeehoControlService(chars)
            if (svc == null) {
                lastErr = "service_missing"
                ble.disconnect()
                continue
            }
            step("authenticating", detail = "步骤 2/6：已连 BLE1 $cname，执行 0x5A→0x5D 认证…")
            val (authOk, authErr) = authenticateBle1(aesKey, encryptValueHex, svc)
            if (authOk) {
                ble1Peripheral = cand
                ble1Name = cname
                ble1ControlSvc = svc
                IosAppLog.event("inductive-3", "BLE1($cname)", "auth_ok svc=${svc.take(8)} svcs=${chars.map { ExternalBmsIdentity.normalizeUuid(it.serviceUuid).take(8) }.distinct().joinToString(",")}")
                break
            }
            lastErr = authErr
            IosAppLog.event("inductive-3", "BLE1($cname)", "auth_retry err=$authErr", failed = true)
            ble.disconnect()
        }

        val matchedBle1 = ble1Peripheral ?: run {
            step("error", reason = lastErr, busy = false, detail = "步骤 2/6 BLE1 认证失败（$lastErr），请确认官方极核 App 已完全退出后台后重试")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        defaults.setObject(matchedBle1.identifier.UUIDString, forKey = KEY_GAUGE_PERIPHERAL_PREFIX + identity.vin)
        defaults.synchronize()

        step("pairing", detail = "步骤 2/6：BLE1($ble1Name) 认证通过，写入 8 字节身份 (0x77)…")
        val (bind1Ack, bind1Err) = sendGaugeCommand(BLE1_BIND_KEY, "0a08" + phoneIdHex, BLE1_BIND_KEY_ACK, 6_000L, ble1ControlSvc)
        if (bind1Ack == null) {
            IosAppLog.event("inductive-3", "BLE1($ble1Name)", "bind_0x77_failed err=$bind1Err", failed = true)
            step("error", reason = bind1Err.ifBlank { "bind_timeout" }, busy = false, detail = "步骤 2/6 BLE1 未响应 0x77 登记（$bind1Err）")
            return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
        }
        IosAppLog.event("inductive-3", "BLE1($ble1Name)", "bind_0x77_ack_ok phoneId=${phoneIdHex.take(6)}..")

        var ble1HidSwitched = false
        if (!cloudAlreadyHid) {
            delay(450L)
            step("pairing", detail = "步骤 2/6：BLE1($ble1Name) 发送 0x78 切换 HID 广播…")
            val (hidAck, _) = sendGaugeCommand(BLE1_SWITCH_HID, "0802", BLE1_SWITCH_HID_ACK, 3_500L, ble1ControlSvc)
            ble1HidSwitched = hidAck != null
            IosAppLog.event("inductive-3", "BLE1($ble1Name)", if (ble1HidSwitched) "hid_0x78_ack_ok" else "hid_0x78_no_reply_continue")
        }

        // 关键步骤：主动读写 BLE1 的 HID(0x1812) 加密特征，唤起 iOS 原生「蓝牙配对请求」弹窗完成 LTK 绑定！
        step("pairing", detail = "步骤 3/6：正在唤起 BLE1($ble1Name) 系统蓝牙配对弹窗，请在系统弹窗中点击「配对」…")
        var (ble1HidBonded, ble1HidDetail) = ble.triggerSystemHidBonding(timeoutMs = 20_000L)
        if (!ble1HidBonded && ble1HidDetail.startsWith("no_hid_1812")) {
            // 若刚刚切了 HID 广播，断开等待 1.5s 重新连一次刷新 GATT 服务列表（获取 0x1812）
            ble.disconnect()
            delay(1_500L)
            gaugeProtocol.clearStream()
            val refreshed = ble.connect(matchedBle1, onNotify = { _, bytes -> handleGaugeNotify(bytes) }, onDisconnect = {})
            if (refreshed != null) {
                val retryRes = ble.triggerSystemHidBonding(timeoutMs = 20_000L)
                ble1HidBonded = retryRes.first
                ble1HidDetail = retryRes.second
                // 重连后补认证以支持 0x7F 查询
                val svc2 = resolveZeehoControlService(refreshed)
                if (svc2 != null) {
                    ble1ControlSvc = svc2
                    authenticateBle1(aesKey, encryptValueHex, svc2)
                }
            }
        }
        IosAppLog.event("inductive-3", "BLE1($ble1Name)", "system_hid_bond=$ble1HidBonded detail=$ble1HidDetail")

        val (q1Code, q1Detail) = queryPairStatusOnConnected(1, phoneIdHex, ble1ControlSvc)
        IosAppLog.event("inductive-3", "BLE1($ble1Name)", "query_0x7f_role1=$q1Detail")

        // ========== 步骤 4/6：BLE2 (ZEEHOK2 / HMI 仪表) 双蓝牙配对 + 系统 HID 弹窗配对 ==========
        var ble2Summary = "无需(2.0)"
        var ble2PairedOk = !needDualBle
        if (needDualBle) {
            ble.disconnect()
            delay(450L)
            step("connecting", detail = "步骤 4/6：BLE1 已完成，正在搜索第二路 BLE2(ZEEHOK2 / HMI 仪表)…")
            val (_, freshBle2) = discoverDualInductiveCandidates(
                ble1Mac = ble1.ifBlank { bleMac },
                ble2Mac = ble2,
                needBle2 = true,
            )
            val ble2Candidates = (initialBle2Candidates + freshBle2)
                .distinctBy { it.identifier.UUIDString }
                .filter { it.identifier.UUIDString != matchedBle1.identifier.UUIDString }
            IosAppLog.event(
                "inductive-3",
                "BLE2(HMI)",
                "candidates=${ble2Candidates.size}(${ble2Candidates.joinToString(",") { it.name.orEmpty().take(18) }})",
            )

            if (ble2Candidates.isEmpty()) {
                ble2Summary = "未扫到 ZEEHOK2（请确认仪表屏幕亮起并靠近车头后重试）"
                IosAppLog.event("inductive-3", "BLE2(HMI)", "no_ble2_found", failed = true)
            } else {
                var ble2Connected = false
                for ((idx, cand2) in ble2Candidates.take(3).withIndex()) {
                    val cname2 = cand2.name?.takeIf { it.isNotBlank() } ?: "ZEEHOK2-${cand2.identifier.UUIDString.take(6)}"
                    step("connecting", detail = "步骤 4/6：正在连接 BLE2 $cname2（${idx + 1}/${minOf(3, ble2Candidates.size)}）…")
                    gaugeProtocol.clearStream()
                    val chars2 = ble.connect(
                        peripheral = cand2,
                        onNotify = { _, bytes -> handleGaugeNotify(bytes) },
                        onDisconnect = {},
                    )
                    if (chars2 == null) {
                        IosAppLog.event("inductive-3", "BLE2($cname2)", "connect_failed", failed = true)
                        continue
                    }
                    ble2Connected = true
                    defaults.setObject(cand2.identifier.UUIDString, forKey = KEY_BLE2_PERIPHERAL_PREFIX + identity.vin)
                    defaults.synchronize()
                    val svcs2 = chars2.map { ExternalBmsIdentity.normalizeUuid(it.serviceUuid).take(8) }.distinct().joinToString(",")
                    val svc2 = resolveZeehoControlService(chars2)
                    IosAppLog.event("inductive-3", "BLE2($cname2)", "connected ctrlSvc=${svc2?.take(8) ?: "none"} svcs=$svcs2")

                    var b2AuthOk = false
                    var b2BindOk = false
                    var b2QueryDetail = "skip"
                    if (svc2 != null) {
                        step("authenticating", detail = "步骤 4/6：BLE2($cname2) 正在执行认证与 0x77 绑定…")
                        val (a2, a2Err) = authenticateBle1(aesKey, encryptValueHex, svc2)
                        b2AuthOk = a2
                        IosAppLog.event("inductive-3", "BLE2($cname2)", "auth=$a2 err=$a2Err")
                        if (a2) {
                            val (bk2, bk2Err) = sendGaugeCommand(BLE1_BIND_KEY, "0a08" + phoneIdHex, BLE1_BIND_KEY_ACK, 6_000L, svc2)
                            b2BindOk = bk2 != null
                            IosAppLog.event("inductive-3", "BLE2($cname2)", "bind_0x77=$b2BindOk err=$bk2Err")
                            if (!cloudAlreadyHid) {
                                delay(350L)
                                sendGaugeCommand(BLE1_SWITCH_HID, "0802", BLE1_SWITCH_HID_ACK, 3_000L, svc2)
                            }
                        }
                    }

                    // 关键步骤：唤起 BLE2 的 iOS 系统「蓝牙配对请求」弹窗！
                    step("pairing", detail = "步骤 4/6：正在唤起 BLE2($cname2) 系统蓝牙配对弹窗，请在系统弹窗中点击「配对」…")
                    var (b2HidOk, b2HidDetail) = ble.triggerSystemHidBonding(timeoutMs = 20_000L)
                    if (!b2HidOk && b2HidDetail.startsWith("no_hid_1812")) {
                        ble.disconnect()
                        delay(1_500L)
                        gaugeProtocol.clearStream()
                        val refreshed2 = ble.connect(cand2, onNotify = { _, bytes -> handleGaugeNotify(bytes) }, onDisconnect = {})
                        if (refreshed2 != null) {
                            val r2 = ble.triggerSystemHidBonding(timeoutMs = 20_000L)
                            b2HidOk = r2.first
                            b2HidDetail = r2.second
                        }
                    }
                    IosAppLog.event("inductive-3", "BLE2($cname2)", "system_hid_bond=$b2HidOk detail=$b2HidDetail")

                    if (svc2 != null && b2AuthOk) {
                        val (_, q2d) = queryPairStatusOnConnected(2, phoneIdHex, svc2)
                        b2QueryDetail = q2d
                        IosAppLog.event("inductive-3", "BLE2($cname2)", "query_0x7f_role2=$q2d")
                    }

                    ble2PairedOk = b2BindOk || b2HidOk
                    ble2Summary = "$cname2(" +
                        (if (svc2 != null) "认证${if (b2AuthOk) "✓" else "×"}/0x77${if (b2BindOk) "✓" else "×"}/" else "纯HID/") +
                        "系统配对${if (b2HidOk) "✓" else "×[$b2HidDetail]"}" +
                        (if (b2QueryDetail != "skip") "/0x7F:$b2QueryDetail" else "") + ")"
                    break
                }
                if (!ble2Connected) {
                    ble2Summary = "ZEEHOK2 连接失败，请唤醒仪表后重试"
                }
            }
        }

        // ========== 步骤 5/6：云端白名单备案（POST app/inductiveUnlock/airLock/save） ==========
        step("pairing", detail = "步骤 5/6：正在同步云端 ${if (targetGen == 2) "2.0" else "3.0"} 白名单…")
        val cloudType = if (targetGen == 2) "2.0" else "3.0"
        val saveBody = buildJsonObject {
            put("inductiveUnlockType", cloudType)
            put("openStatus", 1)
            put("uniqueIdentify", phoneIdHex)
            put("vinNo", identity.vin)
        }
        val cloudOk = runCatching {
            val ticket = repository.prepareFeatureWrite(identity, "inductive_unlock_save", body = saveBody)
            repository.confirmFeatureWrite(ticket.id).ok
        }.getOrDefault(false)

        // ========== 步骤 6/6：回连 BLE1 开启保活遥测并汇报双蓝牙实情 ==========
        ble.disconnect()
        delay(300L)
        gaugeProtocol.clearStream()
        val finalChars = ble.connect(matchedBle1, onNotify = { _, bytes -> handleGaugeNotify(bytes) }, onDisconnect = {})
        if (finalChars != null) {
            val finalSvc = resolveZeehoControlService(finalChars) ?: ZeehoBleUuids.BLE1_SERVICE
            val (reAuthOk, _) = authenticateBle1(aesKey, encryptValueHex, finalSvc)
            if (reAuthOk) sendGaugeCommand(BLE1_PERIOD, "0801", BLE1_PERIOD_ACK, 3_000L, finalSvc)
        }

        val ble1Summary = "$ble1Name(认证✓/0x77✓/系统配对${if (ble1HidBonded) "✓" else "×[$ble1HidDetail]"}/0x7F:$q1Detail)"
        val finalDetail = buildString {
            append("BLE1：$ble1Summary；")
            if (needDualBle) append("BLE2：$ble2Summary；")
            append("云端 $cloudType：${if (cloudOk) "✓" else "未确认"}。")
            if (!ble1HidBonded || (needDualBle && !ble2PairedOk)) {
                append("请检查 iPhone「设置→蓝牙」是否已配对 ZEEHOK1 与 ZEEHOK2（如旧配对异常请先忽略设备后重配）。")
            }
        }
        IosAppLog.event(
            "inductive-3",
            "AE3 Pro 双蓝牙完成",
            "cloudOk=$cloudOk ble1Hid=$ble1HidBonded ble2Ok=$ble2PairedOk q1=$q1Detail type=$cloudType",
        )
        step("ready", reason = "", busy = false, detail = finalDetail, acceptedEvent = true)
        return DeviceHostResult("PAIR_REQUEST_STARTED", true)
    }

    private fun appendMeterLog(line: String) {
        meterLogs.add(line)
        if (meterLogs.size > 200) meterLogs.removeAt(0)
    }

    private fun updateMeterState(
        scanning: Boolean? = null, connected: Boolean? = null, connecting: Boolean? = null,
        busy: Boolean? = null, phase: String? = null, progress: Int? = null,
        result: String? = null, error: String? = null, installedVersion: String? = null,
    ) {
        mutable.update { snap ->
            val cur = snap.meter.toMutableMap()
            cur["revision"] = JsonPrimitive(meterRevision.toString())
            scanning?.let { cur["scanning"] = JsonPrimitive(it) }
            connected?.let { cur["connected"] = JsonPrimitive(it) }
            connecting?.let { cur["connecting"] = JsonPrimitive(it) }
            busy?.let { cur["busy"] = JsonPrimitive(it) }
            phase?.let { cur["phase"] = JsonPrimitive(it) }
            progress?.let { cur["progress"] = JsonPrimitive(it) }
            result?.let { cur["result"] = JsonPrimitive(it) }
            error?.let { cur["error"] = JsonPrimitive(it) }
            installedVersion?.let { cur["installedVersion"] = JsonPrimitive(it) }
            selectedMeterHost?.let { cur["groupOwner"] = JsonPrimitive(it); cur["peerName"] = JsonPrimitive(selectedMeterName) }
            if (pickedPackageName.isNotBlank()) {
                cur["packageName"] = JsonPrimitive(pickedPackageName)
                cur["packageBytes"] = JsonPrimitive((firmwareFile?.bytes ?: pickedPackageBytes?.size?.toLong() ?: 0L).toString())
                cur["localOnly"] = JsonPrimitive(packageLocalOnly)
                cur["packageReady"] = JsonPrimitive(!packageLocalOnly && (firmwareFile != null || pickedPackageBytes?.isNotEmpty() == true))
                cur["packageId"] = JsonPrimitive(meterPackageId.toString())
            }
            if (pickedAudioName.isNotBlank()) cur["audioName"] = JsonPrimitive(pickedAudioName)
            cur["peers"] = buildJsonArray {
                discoveredMeters.forEach { ep ->
                    add(buildJsonObject {
                        put("id", ep.id); put("name", ep.name)
                        put("connected", selectedMeterHost == ep.host && (cur["connected"] == JsonPrimitive(true)))
                        put("connecting", false); put("selected", selectedMeterHost == ep.host); put("preferred", true)
                    })
                }
            }
            cur["log"] = buildJsonArray { meterLogs.forEach { add(JsonPrimitive(it)) } }
            snap.copy(meter = JsonObject(cur))
        }
    }

    private suspend fun handleMeterScan(): DeviceHostResult {
        appendMeterLog("[iOS LAN/P2P] Scanning instrument endpoints (192.168.0.1 / 192.168.49.1)...")
        updateMeterState(scanning = true, error = "")
        val endpoints = IosMeterNetworkClient.discoverMeters()
        discoveredMeters = endpoints
        appendMeterLog("[iOS LAN/P2P] Found " + endpoints.size + " reachable instrument(s).")
        updateMeterState(scanning = false)
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun handleMeterStop(): DeviceHostResult {
        meterRevision++
        selectedMeterHost = null
        appendMeterLog("[iOS LAN/P2P] Disconnected.")
        updateMeterState(scanning = false, connected = false, connecting = false, busy = false)
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun handleMeterConnect(id: String): DeviceHostResult {
        val ep = discoveredMeters.firstOrNull { it.id == id } ?: return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        val revision = ++meterRevision
        selectedMeterHost = ep.host; selectedMeterPort = ep.port; selectedMeterName = ep.name
        updateMeterState(connecting = true, connected = false, error = "")
        val reply = IosMeterNetworkClient.exchangeText(ep.host, ep.port, "VERSION")
        if (closed || revision != meterRevision || !repository.featureIdentityCurrent(identity)) return DeviceHostResult("STALE_RESULT", false)
        if (!reply.ok) {
            appendMeterLog("[iOS LAN/P2P] Connect failed: " + reply.error)
            updateMeterState(connecting = false, connected = false, error = "DEVICE_NOT_CONNECTED")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        appendMeterLog("[iOS LAN/P2P] Connected: " + reply.text.ifBlank { "OK" })
        updateMeterState(connecting = false, connected = true, installedVersion = reply.text.ifBlank { null })
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun handleMeterDetect(): DeviceHostResult {
        val host = selectedMeterHost ?: "192.168.0.1"
        val reply = IosMeterNetworkClient.exchangeText(host, selectedMeterPort, "VERSION")
        if (!reply.ok) {
            appendMeterLog("[iOS LAN/P2P] Detect failed on " + host + ": " + reply.error)
            updateMeterState(error = "DEVICE_NOT_CONNECTED")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        selectedMeterHost = host
        appendMeterLog("[iOS LAN/P2P] Instrument version: " + reply.text)
        updateMeterState(connected = true, installedVersion = reply.text.ifBlank { "connected" }, error = "")
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun handleMeterPickPackage(): DeviceHostResult {
        val picked = pickBinaryFile(listOf(UTTypeData)) ?: return DeviceHostResult("CANCELLED", false)
        if (picked.second.size > 64 * 1024 * 1024) return DeviceHostResult("DEVICE_FILE_TOO_LARGE", false)
        if (closed || !repository.featureIdentityCurrent(identity)) return DeviceHostResult("STALE_RESULT", false)
        firmwareFile?.discard(); firmwareFile = null
        packageLocalOnly = false
        pickedPackageName = picked.first; pickedPackageBytes = picked.second
        meterPackageId++
        appendMeterLog("[iOS] Selected package: " + pickedPackageName + " (" + picked.second.size + " B)")
        updateMeterState(error = "")
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun handleMeterPickAudio(): DeviceHostResult {
        val picked = pickBinaryFile(listOf(UTTypeAudio, UTTypeData)) ?: return DeviceHostResult("CANCELLED", false)
        if (picked.second.size > 8 * 1024 * 1024) return DeviceHostResult("DEVICE_FILE_TOO_LARGE", false)
        pickedAudioName = picked.first; pickedAudioBytes = picked.second
        appendMeterLog("[iOS] Selected audio: " + pickedAudioName + " (" + picked.second.size + " B)")
        updateMeterState(error = "")
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    override suspend fun loadFirmware(file: FirmwareFile, localOnly: Boolean): Boolean {
        if (closed || !repository.featureIdentityCurrent(identity) || repository.state.value.vehicle?.shared != false) return false
        if (file.bytes !in 1..512L * 1024 * 1024 || state.value.meter["busy"] == JsonPrimitive(true)) return false
        firmwareFile?.discard()
        firmwareFile = file
        packageLocalOnly = localOnly
        pickedPackageBytes = null
        pickedPackageName = file.name
        meterPackageId++
        appendMeterLog("[OTA] Verified download ready: bytes=${file.bytes}")
        IosAppLog.event("meter-pack-push", "仪表固件推送", "downloadVerified bytes=${file.bytes}")
        updateMeterState(error = "")
        return true
    }

    private fun meterOtaVersion(bytes: ByteArray): String? {
        if (bytes.size < 0x80) return null
        val magic = bytes.copyOfRange(0, 6).decodeToString()
        if (magic != "GEMINI") return null
        val versionEnd = (0x40 until minOf(0x80, bytes.size)).firstOrNull { bytes[it] == 0.toByte() } ?: minOf(0x80, bytes.size)
        val version = bytes.copyOfRange(0x40, versionEnd).decodeToString()
        return version.takeIf { Regex("[A-Za-z0-9._-]{1,64}").matches(it) }
    }

    private fun meterOtaMd5(data: ByteArray): String =
        IosAppPlatform().digest("MD5", data).joinToString("") { (it.toInt() and 0xFF).toString(16).padStart(2, '0') }

    private fun meterOtaSendFrame(fd: Int, control: Int, command: Int, body: ByteArray, timeoutMs: Int): Boolean {
        val header = ByteArray(10)
        header[0] = 1
        header[1] = control.toByte()
        header[2] = (command and 0xFF).toByte()
        header[3] = ((command ushr 8) and 0xFF).toByte()
        header[4] = ((command ushr 16) and 0xFF).toByte()
        header[5] = ((command ushr 24) and 0xFF).toByte()
        header[6] = (body.size and 0xFF).toByte()
        header[7] = ((body.size ushr 8) and 0xFF).toByte()
        header[8] = ((body.size ushr 16) and 0xFF).toByte()
        header[9] = ((body.size ushr 24) and 0xFF).toByte()
        if (!IosMeterNetworkClient.writeAllInternal(fd, header, timeoutMs)) return false
        return body.isEmpty() || IosMeterNetworkClient.writeAllInternal(fd, body, timeoutMs)
    }

    private fun meterOtaAccept(fd: Int, expected: Int, timeoutMs: Int): JsonObject? {
        val head = IosMeterNetworkClient.readExactInternal(fd, 10, timeoutMs) ?: return null
        if ((head[0].toInt() and 0xFF) != 1 || (head[1].toInt() and 0xFF) != 2) return null
        val command = (head[2].toInt() and 0xFF) or ((head[3].toInt() and 0xFF) shl 8) or
            ((head[4].toInt() and 0xFF) shl 16) or ((head[5].toInt() and 0xFF) shl 24)
        if (command != expected) return null
        val length = (head[6].toInt() and 0xFF) or ((head[7].toInt() and 0xFF) shl 8) or
            ((head[8].toInt() and 0xFF) shl 16) or ((head[9].toInt() and 0xFF) shl 24)
        if (length <= 0 || length > 65536) return null
        val body = IosMeterNetworkClient.readExactInternal(fd, length, timeoutMs) ?: return null
        val obj = runCatching { Json.parseToJsonElement(body.decodeToString()) as? JsonObject }.getOrNull() ?: return null
        return if ((obj["code"] as? JsonPrimitive)?.contentOrNull == "1") obj else null
    }

    private suspend fun handleMeterPushOta(command: DeviceHostCommand, phoneOta: Boolean): DeviceHostResult {
        val meter = state.value.meter
        if (command.params["flash"] != "true" || command.params["packageId"] != meterPackageId.toString() ||
            command.params["revision"].orEmpty() != meter.text("revision") || repository.state.value.vehicle?.shared != false) {
            return DeviceHostResult("STALE_RESULT", false)
        }
        if (meter["busy"] == JsonPrimitive(true)) return DeviceHostResult("DEVICE_BUSY", false)
        if (meter["connected"] != JsonPrimitive(true)) return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        if (packageLocalOnly) return DeviceHostResult("DEVICE_PACKAGE_INVALID", false)
        val file = firmwareFile
        val stored = pickedPackageBytes
        val host = selectedMeterHost ?: return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        val run = IosAppPlatform().randomId()
        fun trace(detail: String, failed: Boolean = false) =
            IosAppLog.event("meter-pack-push", "仪表固件推送", "run=$run $detail", failed)
        val payload = try {
            if (file != null) withContext(Dispatchers.Default) { iosReadBounded(NSURL.fileURLWithPath(file.path), 512 * 1024 * 1024) }
            else stored?.copyOf() ?: return DeviceHostResult("DEVICE_PACKAGE_INVALID", false)
        } catch (_: Exception) {
            return DeviceHostResult("DEVICE_PACKAGE_INVALID", false)
        }
        val size = payload.size.toLong()
        if (size !in 1..(512L * 1024 * 1024)) {
            payload.fill(0)
            return DeviceHostResult("DEVICE_PACKAGE_INVALID", false)
        }
        val port = if (phoneOta) selectedMeterPort else command.params["port"]?.toIntOrNull()?.takeIf { it in 1..65535 }
            ?: return DeviceHostResult("DEVICE_INVALID_DATA", false)
        appendMeterLog("[OTA] connect phone=$phoneOta bytes=$size port=$port")
        trace("started phone=$phoneOta bytes=$size")
        var milestone = -1
        updateMeterState(busy = true, phase = "data", progress = 0, result = "", error = "")
        val progress: (Int) -> Unit = { pct ->
            val step = pct / 25
            if (step > milestone) {
                milestone = step
                trace("sent=$pct%")
                scope.launch { appendMeterLog("[OTA] sent=$pct%") }
            }
            scope.launch { if (state.value.meter["busy"] == JsonPrimitive(true)) updateMeterState(progress = pct) }
        }
        var fd: Int? = null
        try {
            if (phoneOta) {
                val version = meterOtaVersion(payload)
                if (version == null) {
                    trace("package-invalid", true)
                    return DeviceHostResult("DEVICE_PACKAGE_INVALID", false)
                }
                val md5 = meterOtaMd5(payload)
                val model = meterModel()
                fd = IosMeterNetworkClient.openConnectedSocketInternal(host, selectedMeterPort, 5_000)
                    ?: return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
                if (!meterOtaSendFrame(fd, 1, 0x10000011, ByteArray(0), 5_000)) return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                meterOtaAccept(fd, 0x80000011.toInt(), 5_000) ?: return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                val metadata = buildJsonObject {
                    put("fileName", "package.pkg")
                    put("version", version)
                    put("md5", md5)
                    put("fileSize", size)
                    put("vehicleType", model)
                }.toString().encodeToByteArray()
                if (!meterOtaSendFrame(fd, 1, 0x10000001, metadata, 15_000)) return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                meterOtaAccept(fd, 0x80000001.toInt(), 15_000) ?: return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                if (!meterOtaSendFrame(fd, 1, 0x10000002, ByteArray(0), 15_000)) return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                meterOtaAccept(fd, 0x80000002.toInt(), 15_000) ?: return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                var offset = 0
                while (offset < payload.size) {
                    val end = minOf(offset + 4096, payload.size)
                    if (!meterOtaSendFrame(fd, 0, 0x10000005, payload.copyOfRange(offset, end), 15_000)) return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                    offset = end
                    progress(offset * 100 / payload.size)
                    if (offset % (256 * 1024) == 0 && !repository.featureIdentityCurrent(identity)) return DeviceHostResult("STALE_RESULT", false)
                }
                if (!meterOtaSendFrame(fd, 1, 0x10000003, ByteArray(0), 15_000)) return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                meterOtaAccept(fd, 0x80000003.toInt(), 15_000) ?: return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                meterOtaAccept(fd, 0x80000004.toInt(), 60_000) ?: return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
                if (!meterOtaSendFrame(fd, 2, 0x80000004.toInt(), ByteArray(0), 5_000)) return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
            } else {
                val header = "START OTA " + size
                val reply = if (file != null) IosMeterNetworkClient.sendFirmware(host, port, header, file, progress)
                else IosMeterNetworkClient.sendBinary(host, port, header, payload, onProgress = progress)
                if (!reply.ok) {
                    trace("transfer-failed", true)
                    updateMeterState(error = "DEVICE_NOT_CONNECTED")
                    return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
                }
            }
            trace("transferred")
            updateMeterState(busy = false, progress = 100, result = "transferred", error = "")
            return DeviceHostResult("DEVICE_SAVED", true)
        } catch (failure: Throwable) {
            trace("interrupted", true)
            if (failure is kotlinx.coroutines.CancellationException) throw failure
            updateMeterState(busy = false, error = "DEVICE_REQUEST_FAILED")
            return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
        } finally {
            fd?.let { IosMeterNetworkClient.closeInternal(it) }
            payload.fill(0)
            updateMeterState(busy = false, phase = "")
        }
    }

    private suspend fun meterDisplayExchange(host: String, path: String, body: ByteArray = ByteArray(0), timeoutMs: Int = 3_000): Pair<Boolean, String> =
        withContext(Dispatchers.IO) {
            val fd = IosMeterNetworkClient.openConnectedSocketInternal(host, 10086, timeoutMs)
                ?: return@withContext false to "CONNECT_FAILED"
            try {
                val headers = ("POST /zeehomb-display/" + path + " HTTP/1.1\r\n" +
                    "Host: " + host + ":10086\r\n" +
                    "Origin: https://lswlc33.github.io\r\n" +
                    "X-Zeehomb-Meter: 1\r\nConnection: close\r\n" +
                    "Content-Length: " + body.size + "\r\n\r\n").encodeToByteArray()
                if (!IosMeterNetworkClient.writeAllInternal(fd, headers, timeoutMs)) return@withContext false to "WRITE_FAILED"
                if (body.isNotEmpty() && !IosMeterNetworkClient.writeAllInternal(fd, body, timeoutMs)) return@withContext false to "WRITE_FAILED"
                val raw = IosMeterNetworkClient.readHttpBodyInternal(fd, timeoutMs, max = 1024)
                    ?: return@withContext false to "INVALID_REPLY"
                true to raw
            } finally {
                IosMeterNetworkClient.closeInternal(fd)
            }
        }

    private suspend fun meterModel(): String {
        val state = repository.state.value
        val home = state.responses["vehicle_home"]?.obj()
        val raw = if (home?.text("vinNo") == identity.vin) home?.text("vehicleType").orEmpty() else ""
        return raw.ifBlank { state.vehicle?.raw?.text("vehicleType").orEmpty() }.filterNot(Char::isWhitespace).uppercase()
    }

    private suspend fun handleMeterActualSpeed(params: Map<String, String>): DeviceHostResult {
        val version = params["version"].orEmpty()
        val model = meterModel()
        val host = selectedMeterHost ?: "192.168.0.1"
        val requested = params["enabled"] == "true"
        val (ok, reply) = meterDisplayExchange(host, "display", ("ZHSPD1" + (if (requested) "1" else "0")).encodeToByteArray())
        if (!ok) {
            updateMeterState(error = "DEVICE_REQUEST_FAILED")
            return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
        }
        val match = Regex(Regex.escape(model) + " (WS\\.[0-9]+\\.[0-9]+) ([01])\n").matchEntire(reply)
        if (match == null || match.groupValues[1] != version || (match.groupValues[2] == "1") != requested) {
            updateMeterState(error = "DEVICE_REQUEST_FAILED")
            return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
        }
        updateMeterState(connected = true, error = "")
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun handleMeterCard(params: Map<String, String>, cardCount: Boolean): DeviceHostResult {
        val version = params["version"].orEmpty()
        val model = meterModel()
        val host = selectedMeterHost ?: "192.168.0.1"
        val value = if (cardCount) params["count"]?.toIntOrNull() else params["opacity"]?.toIntOrNull()
        val action = if (cardCount) 'C' else 'O'
        if (value == null || (cardCount && value !in 1..2) || (!cardCount && value !in 0..100)) {
            return DeviceHostResult("DEVICE_INVALID_DATA", false)
        }
        val command = "ZHCAR1" + action + value.toString().padStart(3, '0')
        val (ok, reply) = meterDisplayExchange(host, "display", command.encodeToByteArray())
        if (!ok) {
            updateMeterState(error = "DEVICE_REQUEST_FAILED")
            return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
        }
        val prefix = "$model $version CARD "
        val tail = reply.removeSuffix("\n").takeIf { it.startsWith(prefix) }?.substring(prefix.length)
        val match = tail?.let { Regex("([0-9]{3}) ([12])").matchEntire(it) }
        val opacity = match?.groupValues?.get(1)?.toIntOrNull()
        val count = match?.groupValues?.get(2)?.toIntOrNull()
        if (opacity == null || count == null || (cardCount && count != value) || (!cardCount && opacity != value)) {
            updateMeterState(error = "DEVICE_REQUEST_FAILED")
            return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
        }
        updateMeterState(connected = true, error = "")
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun handleMeterKey(params: Map<String, String>): DeviceHostResult {
        val version = params["version"].orEmpty()
        val model = meterModel()
        val host = selectedMeterHost ?: "192.168.0.1"
        val enabled = params["enabled"] == "true"
        val single = params["single"]?.toIntOrNull() ?: return DeviceHostResult("DEVICE_INVALID_DATA", false)
        val twice = params["twice"]?.toIntOrNull() ?: return DeviceHostResult("DEVICE_INVALID_DATA", false)
        val hold = params["hold"]?.toIntOrNull() ?: return DeviceHostResult("DEVICE_INVALID_DATA", false)
        val gapMs = params["gapMs"]?.toIntOrNull() ?: return DeviceHostResult("DEVICE_INVALID_DATA", false)
        val holdMs = params["holdMs"]?.toIntOrNull() ?: return DeviceHostResult("DEVICE_INVALID_DATA", false)
        if (single !in 0..6 || twice !in 0..6 || hold !in 0..6 || gapMs !in 150..700 || holdMs !in 400..4000) {
            return DeviceHostResult("DEVICE_INVALID_DATA", false)
        }
        val settings = (if (enabled) "1" else "0") + single.toString() + twice.toString() + hold.toString() +
            gapMs.toString().padStart(4, '0') + holdMs.toString().padStart(4, '0')
        val (ok, reply) = meterDisplayExchange(host, "display", ("ZHKEY1" + settings).encodeToByteArray())
        if (!ok) {
            updateMeterState(error = "DEVICE_REQUEST_FAILED")
            return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
        }
        val prefix = "$model $version KEY "
        val value = reply.removeSuffix("\n").takeIf { it.startsWith(prefix) }?.substring(prefix.length)
        if (value != settings) {
            updateMeterState(error = "DEVICE_REQUEST_FAILED")
            return DeviceHostResult("DEVICE_REQUEST_FAILED", false)
        }
        updateMeterState(connected = true, error = "")
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun handleMeterSendAudio(slot: String): DeviceHostResult {
        val bytes = pickedAudioBytes ?: return DeviceHostResult("DEVICE_PACKAGE_INVALID", false)
        val host = selectedMeterHost ?: "192.168.0.1"
        val reply = IosMeterNetworkClient.sendBinary(host, selectedMeterPort, "AUDIO " + slot + " " + bytes.size, bytes)
        if (!reply.ok) {
            appendMeterLog("[iOS LAN/P2P] Audio push failed: " + reply.error)
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        appendMeterLog("[iOS LAN/P2P] Audio queued to slot " + slot)
        return DeviceHostResult("DEVICE_AUDIO_QUEUED", true)
    }

    private fun handleMeterCopyLog(): DeviceHostResult {
        UIPasteboard.generalPasteboard.string = meterLogs.joinToString("\n").ifBlank { "—" }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private suspend fun pickBinaryFile(types: List<platform.UniformTypeIdentifiers.UTType>, limit: Int? = null): Pair<String, ByteArray>? =
        withContext(Dispatchers.Main.immediate) {
            val vc = presenter() ?: return@withContext null
            val url = suspendCancellableCoroutine<NSURL?> { cont ->
                val picker = UIDocumentPickerViewController(forOpeningContentTypes = types, asCopy = limit == null).apply {
                    allowsMultipleSelection = false
                }
                val del = BinaryPickerDelegate { pickedUrl ->
                    pickerSession = null
                    if (cont.isActive) cont.resume(pickedUrl)
                }
                pickerSession = del
                picker.delegate = del
                cont.invokeOnCancellation {
                    pickerSession = null
                    vc.dismissViewControllerAnimated(true, completion = null)
                }
                vc.presentViewController(picker, animated = true, completion = null)
            } ?: return@withContext null
            val scoped = runCatching { url.startAccessingSecurityScopedResource() }.getOrDefault(false)
            try {
                val name = (url.lastPathComponent ?: "file.bin").take(200)
                val maxBytes = limit ?: 64 * 1024 * 1024
                val bytes = withContext(Dispatchers.Default) {
                    runCatching { iosReadBounded(url, maxBytes) }.getOrNull()
                } ?: return@withContext null
                if (bytes.isEmpty()) return@withContext null
                name to bytes
            } finally {
                if (scoped) runCatching { url.stopAccessingSecurityScopedResource() }
            }
        }

    override fun close() {
        closed = true
        applyScreenAwake()
        appObservers.forEach { NSNotificationCenter.defaultCenter.removeObserver(it) }
        firmwareFile?.discard(); firmwareFile = null
        pickedPackageBytes?.fill(0); pickedPackageBytes = null
        pickedAudioBytes?.fill(0); pickedAudioBytes = null
        gaugeConnected = false
        gaugeWaitCommand = null
        gaugeWaitDeferred?.cancel()
        gaugeWaitDeferred = null
        gaugeProtocol.clearStream()
        if (route == "external_devices") externalHost.stopScan()
        stopGpsUpdates()
        ble.close()
        scope.cancel()
    }

    private companion object {
        private const val KEY_POWER_FORMULA = "zeehocoui.gauge.formula.v1"
        private const val KEY_MAX_POWER = "zeehocoui.gauge.max_power.v1"
        private const val KEY_MAX_INPUT_POWER = "zeehocoui.gauge.max_input_power.v1"
        private const val KEY_BOOST_STYLE = "zeehocoui.gauge.boost_style.v1"
        private const val KEY_BOOST_THRESHOLD = "zeehocoui.gauge.boost_threshold.v1"
        private const val KEY_GPS_MODE = "zeehocoui.gauge.gps_mode.v1"
        private const val KEY_GAUGE_PERIPHERAL_PREFIX = "zeehocoui.gauge.peripheral.v1."
        private const val KEY_BLE2_PERIPHERAL_PREFIX = "zeehocoui.ble2.peripheral.v1."
        private const val KEY_INDUCTIVE_PHONE_ID = "zeehocoui.inductive.phone_id.v1"
        private const val BLE1_AUTH = 90
        private const val BLE1_CHALLENGE = 91
        private const val BLE1_RESPONSE = 92
        private const val BLE1_AUTH_RESULT = 93
        private const val BLE1_VIRTUAL = 114
        private const val BLE1_BIND_KEY = 0x77
        private const val BLE1_SWITCH_HID = 0x78
        private const val BLE1_PERIOD = 124
        private const val BLE1_PAIR_QUERY = 127
        private const val BLE1_DEFAULT_RESULT = 0xf2
        private const val BLE1_DASH_RESULT = 0xf3
        private const val BLE1_BIND_KEY_ACK = 0xf7
        private const val BLE1_SWITCH_HID_ACK = 0xf8
        private const val BLE1_PERIOD_ACK = 0xfc
        private const val BLE1_PERIOD_RESULT = 0xfd
        private const val BLE1_PAIR_QUERY_ACK = 0xff
    }
}

/**
 * 宿主级共享 iOS 蓝牙外设（ANT BMS / 蚂蚁保护板等）会话控制器：
 * 1) 独立持有 CoreBluetooth 链路，不与 AE3 Pro 车机 BLE1 冲突，离开外设页不掉线；
 * 2) 为 HomePageHost.homeExternal(identity) 提供跨页实时数据流，并自动静默重连已记住的保护板；
 * 3) 兼容系统已托管连接的外设（retrieveConnectedPeripherals FFE0/FF00/FEE9/FA00），3 秒无回包自动翻转写模式。
 */
private class IosSharedExternalBmsHost(
    private val repository: AppRepository,
) {
    private val defaults = NSUserDefaults.standardUserDefaults
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val ble = IosBleTransport()
    private val discovered = LinkedHashMap<String, DeviceExternalDevice>()

    private var protocol: ExternalBmsProtocol? = null
    private var pollJob: Job? = null
    private var silentReconnectJob: Job? = null
    private var autoReconnectJob: Job? = null
    private var sessionId: Long = 0L
    private var connectedAtMs: Long = 0L
    private var channelStartedAtMs: Long = 0L
    private var lastDataAtMs: Long = 0L
    private var lastReading: ExternalBmsReading = ExternalBmsReading()
    private var writeWithResponse: Boolean = true
    private var writeFlipped: Boolean = false
    private var writeServiceUuid: String = ""
    private var writeCharUuid: String = ""
    private var notifyCharUuid: String = ""
    private var candidateChannels: List<Pair<IosBleCharacteristicInfo, IosBleCharacteristicInfo>> = emptyList()
    private var activeChannelIndex: Int = 0
    private var activeSecret: String? = null
    private var manuallyDisconnected: Boolean = false
    private var autoReconnectAttempts: Int = 0
    private var loggedProfileThisSession: Boolean = false
    private var loggedDirectionThisSession: Boolean = false
    private var sessionRxFrames: Int = 0
    private var sessionTxFrames: Int = 0

    private val mutable = MutableStateFlow(
        DeviceExternalSnapshot(
            remembered = loadRemembered(),
            bluetoothSupported = true,
            bluetoothEnabled = ble.isPoweredOn(),
            permissionGranted = ble.isAuthorized(),
            vehicleAvailable = true,
        ),
    )
    val state: StateFlow<DeviceExternalSnapshot> = mutable.asStateFlow()

    fun syncVehicleAvailability(available: Boolean) {
        mutable.update { it.copy(vehicleAvailable = available) }
    }

    suspend fun refreshBluetoothStateIfAuthorized() {
        if (!ble.isAuthorized()) return
        val on = ble.waitForPoweredOn(1_500L)
        mutable.update { it.copy(permissionGranted = true, bluetoothEnabled = on) }
    }

    /** 首页调用：仅在已授权蓝牙且存在已记住外设（如 ANT~BLE24EKCB-3A8L）且未手动断开时静默重连。 */
    fun homeFeed(identity: AppFeatureIdentity): StateFlow<DeviceExternalSnapshot> {
        syncVehicleAvailability(identity.vin.isNotBlank())
        val remembered = mutable.value.remembered ?: loadRemembered()
        if (remembered != null && remembered.family.supportsConnection && !manuallyDisconnected && ble.isAuthorized()) {
            val cur = mutable.value
            if (!cur.connected && !cur.busy && silentReconnectJob?.isActive != true) {
                silentReconnectJob = scope.launch {
                    if (!repository.featureIdentityCurrent(identity)) return@launch
                    val on = ble.waitForPoweredOn(2_000L)
                    if (!on) return@launch
                    if (!manuallyDisconnected && !mutable.value.connected && !mutable.value.busy) {
                        autoReconnectAttempts = 0
                        connectInternal(
                            params = buildMap {
                                put("id", remembered.id)
                                put("family", remembered.family.name)
                                activeSecret?.let { put("secret", it) }
                            },
                            explicit = false,
                        )
                    }
                }
            }
        }
        return state
    }

    suspend fun scan(): DeviceHostResult {
        if (!ble.isAuthorized()) {
            ble.requestAuthorizationIfNeeded(true)
            mutable.update { it.copy(permissionGranted = false, error = "PERMISSION") }
            return DeviceHostResult("PERMISSION_REQUIRED", false)
        }
        if (!ble.waitForPoweredOn()) {
            mutable.update { it.copy(bluetoothEnabled = false, error = "BLUETOOTH_OFF") }
            return DeviceHostResult("BLUETOOTH_REQUIRED", false)
        }
        discovered.clear()
        mutable.update {
            it.copy(
                scanning = true,
                bluetoothEnabled = true,
                permissionGranted = true,
                error = "",
                devices = emptyList(),
            )
        }
        // 先收集已被 iOS 系统托管连接的保护板（如 ANT~BLE24EKCB-3A8L），防止扫描时看不到
        for (p in ble.retrieveConnectedPeripherals(BMS_KNOWN_SERVICES)) {
            val id = p.identifier.UUIDString
            val name = p.name.orEmpty().trim().ifBlank { id.take(8) }
            if (ExternalBmsIdentity.excludesController(name)) continue
            val family = classifyFamily(name, BMS_KNOWN_SERVICES, ByteArray(0))
            discovered[id] = DeviceExternalDevice(id, name, family, -60)
        }
        if (discovered.isNotEmpty()) {
            mutable.update { it.copy(devices = discovered.values.toList()) }
        }
        ble.startScan(emptyList()) { scanned ->
            if (ExternalBmsIdentity.excludesController(scanned.name)) return@startScan
            val family = classifyFamily(scanned.name, scanned.serviceUuids, scanned.manufacturerData)
            discovered[scanned.id] = DeviceExternalDevice(scanned.id, scanned.name, family, scanned.rssi)
            mutable.update { it.copy(devices = discovered.values.toList()) }
        }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    fun stopScan(): DeviceHostResult {
        ble.stopScan()
        mutable.update { it.copy(scanning = false) }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    suspend fun retry(): DeviceHostResult {
        val remembered = mutable.value.remembered ?: return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        manuallyDisconnected = false
        autoReconnectAttempts = 0
        cancelAutoReconnect()
        val params = buildMap {
            put("id", remembered.id)
            put("family", remembered.family.name)
            activeSecret?.let { put("secret", it) }
        }
        return connectInternal(params, explicit = true)
    }

    suspend fun connect(params: Map<String, String>): DeviceHostResult {
        manuallyDisconnected = false
        autoReconnectAttempts = 0
        cancelAutoReconnect()
        return connectInternal(params, explicit = true)
    }

    private suspend fun connectInternal(params: Map<String, String>, explicit: Boolean): DeviceHostResult {
        val id = params["id"].orEmpty()
        if (id.isBlank()) return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        if (!ble.isAuthorized()) {
            ble.requestAuthorizationIfNeeded(explicit)
            mutable.update { it.copy(permissionGranted = false, error = "PERMISSION") }
            return DeviceHostResult("PERMISSION_REQUIRED", false)
        }
        if (!ble.waitForPoweredOn()) {
            mutable.update { it.copy(bluetoothEnabled = false, error = "BLUETOOTH_OFF") }
            return DeviceHostResult("BLUETOOTH_REQUIRED", false)
        }
        ble.stopScan()
        stopPolling()
        val scanned = discovered[id]
        val prevRemembered = mutable.value.remembered?.takeIf { it.id == id }
        val explicitFamily = params["family"]?.let { name -> DeviceExternalFamily.entries.firstOrNull { it.name == name } }
        val family = explicitFamily ?: scanned?.family ?: prevRemembered?.family ?: DeviceExternalFamily.UNKNOWN
        if (!family.supportsConnection) {
            mutable.update { it.copy(busy = false, connected = false, connection = "DISCONNECTED", error = "UNSUPPORTED_FAMILY") }
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        val secret = params["secret"]?.takeIf { it.isNotBlank() } ?: activeSecret
        val proto = ExternalBmsProtocol.forFamily(family, secret) ?: run {
            mutable.update { it.copy(busy = false, connected = false, connection = "DISCONNECTED", error = "UNSUPPORTED_FAMILY") }
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        val device = DeviceExternalDevice(id, scanned?.name ?: prevRemembered?.name ?: id.take(8), family, scanned?.rssi)
        activeSecret = secret
        saveRemembered(device)
        mutable.update {
            it.copy(
                scanning = false,
                busy = true,
                permissionGranted = true,
                bluetoothEnabled = true,
                remembered = device,
                connection = "CONNECTING",
                voltage = null,
                current = null,
                power = null,
                deltaVoltage = null,
                temperature = null,
                chargeState = "",
                soc = null,
                soh = null,
                cellCount = null,
                chemistry = "",
                totalAh = null,
                remainingAh = null,
                cycleCount = null,
                chargeMosOn = null,
                dischargeMosOn = null,
                balanceOn = null,
                mosTemperature = null,
                balanceTemperature = null,
                sensorTemperatures = emptyList(),
                cellVoltages = emptyList(),
                rxFrames = 0,
                txFrames = 0,
                stale = false,
                lastDataAtMs = 0L,
                error = "",
            )
        }

        var peripheral = ble.findPeripheral(id)
            ?: ble.retrievePeripheral(id)
            ?: ble.retrieveConnectedPeripherals(BMS_KNOWN_SERVICES).firstOrNull { it.identifier.UUIDString == id }
        if (peripheral == null) {
            val hit = CompletableDeferred<CBPeripheral>()
            ble.startScan(emptyList()) { dev ->
                if (dev.id == id && !hit.isCompleted) hit.complete(dev.peripheral)
            }
            peripheral = withTimeoutOrNull(4_500L) { hit.await() }
            ble.stopScan()
        }
        if (peripheral == null) {
            mutable.update { it.copy(busy = false, connected = false, connection = "DISCONNECTED", error = "CONNECT_FAILED") }
            scheduleAutoReconnectIfNeeded("scan_not_found")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }

        val curSessionId = ++sessionId
        protocol = proto
        lastReading = ExternalBmsReading()
        lastDataAtMs = 0L
        loggedProfileThisSession = false
        loggedDirectionThisSession = false
        sessionRxFrames = 0
        sessionTxFrames = 0
        val chars = ble.connect(
            peripheral = peripheral,
            onNotify = { charUuid, bytes -> handleNotify(curSessionId, charUuid, bytes) },
            onDisconnect = { reason ->
                if (curSessionId == sessionId) {
                    stopPolling()
                    mutable.update { it.copy(connected = false, busy = false, connection = "DISCONNECTED", telemetryDevice = null) }
                    IosAppLog.event("ant-bms", "iOS 保护板", "意外断开 name=${device.name} reason=${reason ?: "unknown"}")
                    scheduleAutoReconnectIfNeeded(reason ?: "disconnected")
                }
            },
        )
        if (chars == null || curSessionId != sessionId) {
            stopPolling()
            mutable.update { it.copy(busy = false, connected = false, connection = "DISCONNECTED", error = "CONNECT_FAILED") }
            scheduleAutoReconnectIfNeeded("connect_failed")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        val channels = selectChannels(family, chars)
        if (channels.isEmpty()) {
            stopPolling()
            ble.disconnect()
            mutable.update { it.copy(busy = false, connected = false, connection = "DISCONNECTED", error = "UNSUPPORTED_GATT") }
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        candidateChannels = channels
        activeChannelIndex = 0

        suspend fun activateChannel(index: Int): Boolean {
            val (wChar, nChar) = candidateChannels[index]
            writeServiceUuid = ExternalBmsIdentity.normalizeUuid(wChar.serviceUuid)
            writeCharUuid = ExternalBmsIdentity.normalizeUuid(wChar.uuid)
            notifyCharUuid = ExternalBmsIdentity.normalizeUuid(nChar.uuid)
            // ANT BMS 在 iOS CoreBluetooth 上默认先用 WriteWithoutResponse（支持时更快），若 3 秒无回包自动翻转
            writeWithResponse = if (family == DeviceExternalFamily.ANT && wChar.supportsWriteWithoutResponse) false else wChar.supportsWriteWithResponse
            writeFlipped = false
            protocol?.reset()
            mutable.update { it.copy(connection = "SUBSCRIBING") }
            val notifyOk = ble.enableNotifyAndWait(nChar.uuid, timeoutMs = 4_000L, serviceUuid = nChar.serviceUuid)
            if ((!notifyOk && family != DeviceExternalFamily.YANYANG) || curSessionId != sessionId) return false
            delay(120L)
            channelStartedAtMs = (NSDate().timeIntervalSince1970 * 1000.0).toLong()
            val label = if (index == 0) "默认通道" else "备用通道#$index"
            IosAppLog.event("ant-bms", "iOS 保护板", "$label ch=${wChar.uuid}->${nChar.uuid} (候选 ${candidateChannels.size} 条)")
            val initOk = sendFrames(proto.initialFrames())
            if (!initOk && wChar.supportsWriteWithResponse && wChar.supportsWriteWithoutResponse) {
                writeWithResponse = !writeWithResponse
                writeFlipped = true
                sendFrames(proto.initialFrames())
            }
            return true
        }

        if (!activateChannel(0)) {
            stopPolling()
            ble.disconnect()
            mutable.update { it.copy(busy = false, connected = false, connection = "DISCONNECTED", error = "NOTIFY_FAILED") }
            scheduleAutoReconnectIfNeeded("notify_failed")
            return DeviceHostResult("DEVICE_NOT_CONNECTED", false)
        }
        connectedAtMs = channelStartedAtMs
        mutable.update {
            it.copy(
                busy = false,
                connected = true,
                connection = "WAITING_DATA",
                telemetryDevice = device,
                error = "",
            )
        }
        pollJob = scope.launch {
            while (curSessionId == sessionId) {
                delay(1_000L)
                if (curSessionId != sessionId) break
                val now = (NSDate().timeIntervalSince1970 * 1000.0).toLong()
                val curPair = candidateChannels.getOrNull(activeChannelIndex)
                val canFlip = curPair != null && curPair.first.supportsWriteWithResponse && curPair.first.supportsWriteWithoutResponse
                if (lastDataAtMs == 0L && canFlip && !writeFlipped && now - channelStartedAtMs >= 3_000L) {
                    writeWithResponse = !writeWithResponse
                    writeFlipped = true
                    IosAppLog.event("ant-bms", "iOS 保护板", "3s 无回包翻转写模式 withResponse=$writeWithResponse")
                    val retryFrames = proto.initialFrames().ifEmpty { proto.nextPollFrames() }
                    sendFrames(retryFrames)
                    continue
                }
                // Z-Link 同款备用通道顺次切换：当前通道 6 秒无有效帧则切下一条候选通道（如 FFE1→FFF3/FFF4→FFF5/FFF6）
                if (lastDataAtMs == 0L && activeChannelIndex + 1 < candidateChannels.size && now - channelStartedAtMs >= 6_000L) {
                    val nextIdx = activeChannelIndex + 1
                    activeChannelIndex = nextIdx
                    if (activateChannel(nextIdx)) {
                        mutable.update { it.copy(connection = "WAITING_DATA", error = "") }
                        continue
                    }
                }
                val totalTimeoutMs = 15_000L + (candidateChannels.size - 1) * 6_000L
                if (lastDataAtMs == 0L && now - connectedAtMs >= totalTimeoutMs) {
                    mutable.update { it.copy(stale = true, error = "DATA_TIMEOUT") }
                } else if (lastDataAtMs > 0L && now - lastDataAtMs >= 15_000L) {
                    mutable.update { it.copy(stale = true) }
                }
                val activeProto = protocol ?: break
                val pollFrames = activeProto.nextPollFrames()
                if (pollFrames.isNotEmpty()) sendFrames(pollFrames)
            }
        }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun cancelAutoReconnect() {
        autoReconnectJob?.cancel()
        autoReconnectJob = null
    }

    private fun scheduleAutoReconnectIfNeeded(reason: String) {
        if (manuallyDisconnected || !ble.isAuthorized()) return
        val remembered = mutable.value.remembered ?: loadRemembered() ?: return
        if (!remembered.family.supportsConnection) return
        if (autoReconnectAttempts >= RECONNECT_DELAYS_MS.size) {
            IosAppLog.event("ant-bms", "iOS 保护板", "已达最大自动重连次数(${RECONNECT_DELAYS_MS.size})，等待回到首页或手动重试")
            return
        }
        if (autoReconnectJob?.isActive == true) return
        val attempt = autoReconnectAttempts + 1
        val delayMs = RECONNECT_DELAYS_MS[autoReconnectAttempts]
        autoReconnectAttempts = attempt
        IosAppLog.event("ant-bms", "iOS 保护板", "排重连第 $attempt 次 · ${delayMs / 1000} 秒后（原因：$reason）")
        autoReconnectJob = scope.launch {
            delay(delayMs)
            if (manuallyDisconnected || mutable.value.connected || mutable.value.busy) return@launch
            if (!ble.waitForPoweredOn(2_000L)) return@launch
            connectInternal(
                params = buildMap {
                    put("id", remembered.id)
                    put("family", remembered.family.name)
                    activeSecret?.let { put("secret", it) }
                },
                explicit = false,
            )
        }
    }

    fun disconnect(): DeviceHostResult {
        manuallyDisconnected = true
        autoReconnectAttempts = 0
        cancelAutoReconnect()
        stopPolling()
        ble.disconnect()
        mutable.update { it.copy(connected = false, busy = false, connection = "DISCONNECTED", telemetryDevice = null) }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    fun forget(): DeviceHostResult {
        manuallyDisconnected = true
        autoReconnectAttempts = 0
        cancelAutoReconnect()
        stopPolling()
        ble.disconnect()
        activeSecret = null
        defaults.removeObjectForKey(KEY_EXTERNAL_REMEMBERED)
        defaults.synchronize()
        mutable.update {
            it.copy(
                remembered = null, connected = false, telemetryDevice = null, connection = "DISCONNECTED", error = "",
                soc = null, soh = null, cellCount = null, chemistry = "", totalAh = null, remainingAh = null,
                cycleCount = null, chargeMosOn = null, dischargeMosOn = null, balanceOn = null,
                mosTemperature = null, balanceTemperature = null, sensorTemperatures = emptyList(),
                cellVoltages = emptyList(), rxFrames = 0, txFrames = 0,
            )
        }
        return DeviceHostResult("DEVICE_SAVED", true)
    }

    private fun stopPolling() {
        sessionId += 1L
        pollJob?.cancel()
        pollJob = null
        protocol?.reset()
        protocol = null
    }

    private fun handleNotify(sid: Long, characteristicUuid: String, bytes: ByteArray) {
        if (sid != sessionId || bytes.isEmpty()) return
        if (notifyCharUuid.isNotBlank() && ExternalBmsIdentity.normalizeUuid(characteristicUuid) != notifyCharUuid) return
        val proto = protocol ?: return
        val readings = runCatching { proto.onNotification(bytes) }.getOrDefault(emptyList())
        if (readings.isEmpty()) return
        var merged = lastReading
        for (r in readings) {
            sessionRxFrames += 1
            merged = merged.copy(
                voltage = r.voltage ?: merged.voltage,
                current = r.current ?: merged.current,
                power = r.power ?: merged.power,
                deltaVoltage = r.deltaVoltage ?: merged.deltaVoltage,
                temperature = r.temperature ?: merged.temperature,
                chargeState = r.chargeState ?: merged.chargeState,
                soc = r.soc ?: merged.soc,
                soh = r.soh ?: merged.soh,
                cellCount = r.cellCount ?: merged.cellCount,
                chemistry = r.chemistry ?: merged.chemistry,
                totalAh = r.totalAh ?: merged.totalAh,
                remainingAh = r.remainingAh ?: merged.remainingAh,
                cycleCount = r.cycleCount ?: merged.cycleCount,
                chargeMosOn = r.chargeMosOn ?: merged.chargeMosOn,
                dischargeMosOn = r.dischargeMosOn ?: merged.dischargeMosOn,
                balanceOn = r.balanceOn ?: merged.balanceOn,
                mosTemperature = r.mosTemperature ?: merged.mosTemperature,
                balanceTemperature = r.balanceTemperature ?: merged.balanceTemperature,
                sensorTemperatures = if (r.sensorTemperatures.isNotEmpty()) r.sensorTemperatures else merged.sensorTemperatures,
                cellVoltages = if (r.cellVoltages.isNotEmpty()) r.cellVoltages else merged.cellVoltages,
            )
        }
        lastReading = merged
        autoReconnectAttempts = 0
        val now = (NSDate().timeIntervalSince1970 * 1000.0).toLong()
        lastDataAtMs = now
        if (!loggedProfileThisSession && (merged.cellCount != null || merged.soc != null)) {
            loggedProfileThisSession = true
            IosAppLog.event(
                "ant-bms",
                "iOS 保护板",
                "BMS 档案 · ${merged.cellCount?.let { "${it}S" } ?: "--"} ${merged.chemistry.orEmpty()} SOC=${merged.soc ?: -1}% SOH=${merged.soh ?: -1}%",
            )
        }
        val checkV = merged.voltage
        val checkI = merged.current
        if (!loggedDirectionThisSession && checkV != null && checkI != null && kotlin.math.abs(checkI) >= 0.5) {
            loggedDirectionThisSession = true
            val calcW = (checkV * checkI).toInt()
            val repW = merged.power?.toInt()
            IosAppLog.event(
                "ant-bms",
                "iOS 保护板",
                "方向自检 · I=${checkI}A 状态=${merged.chargeState?.name ?: "--"} P=U×I=${calcW}W 报=${repW ?: "--"}W",
            )
        }
        mutable.update {
            it.copy(
                connected = true,
                busy = false,
                connection = "CONNECTED",
                voltage = merged.voltage,
                current = merged.current,
                power = merged.power,
                deltaVoltage = merged.deltaVoltage,
                temperature = merged.temperature,
                chargeState = merged.chargeState?.name ?: "",
                soc = merged.soc,
                soh = merged.soh,
                cellCount = merged.cellCount,
                chemistry = merged.chemistry.orEmpty(),
                totalAh = merged.totalAh,
                remainingAh = merged.remainingAh,
                cycleCount = merged.cycleCount,
                chargeMosOn = merged.chargeMosOn,
                dischargeMosOn = merged.dischargeMosOn,
                balanceOn = merged.balanceOn,
                mosTemperature = merged.mosTemperature,
                balanceTemperature = merged.balanceTemperature,
                sensorTemperatures = merged.sensorTemperatures,
                cellVoltages = merged.cellVoltages,
                rxFrames = sessionRxFrames,
                txFrames = sessionTxFrames,
                stale = false,
                lastDataAtMs = now,
                error = "",
            )
        }
    }

    private suspend fun sendFrames(frames: List<ByteArray>): Boolean {
        if (frames.isEmpty()) return true
        for (frame in frames) {
            if (frame.isEmpty()) continue
            val ok = ble.write(
                characteristicUuid = writeCharUuid,
                payload = frame,
                withResponse = writeWithResponse,
                timeoutMs = 3_500L,
                serviceUuid = writeServiceUuid,
                maxChunkBytes = 20,
            )
            if (!ok) return false
            sessionTxFrames += 1
            if (frames.size > 1) delay(60L)
        }
        return true
    }

    private fun parseManufacturerIds(data: ByteArray): List<Int> {
        if (data.size < 2) return emptyList()
        val id = (data[0].toInt() and 0xff) or ((data[1].toInt() and 0xff) shl 8)
        return listOf(id)
    }

    private fun classifyFamily(name: String, services: List<String>, manufacturerData: ByteArray): DeviceExternalFamily {
        val byName = ExternalBmsIdentity.matchName(name)
        if (byName != DeviceExternalFamily.UNKNOWN) return byName
        val hints = ExternalBmsIdentity.serviceHints(services, parseManufacturerIds(manufacturerData))
        return hints.singleOrNull() ?: DeviceExternalFamily.UNKNOWN
    }

    private fun selectChannels(family: DeviceExternalFamily, chars: List<IosBleCharacteristicInfo>): List<Pair<IosBleCharacteristicInfo, IosBleCharacteristicInfo>> {
        val profiles = ExternalBmsIdentity.gattProfiles(family)
        val out = mutableListOf<Pair<IosBleCharacteristicInfo, IosBleCharacteristicInfo>>()
        val seen = LinkedHashSet<String>()
        for (profile in profiles) {
            val inService = chars.filter { ExternalBmsIdentity.normalizeUuid(it.serviceUuid) == profile.serviceUuid }
            if (inService.isEmpty()) continue
            val pair = if (profile.discoverByProperties) {
                val w = inService.firstOrNull { it.writable }
                val n = inService.firstOrNull { it.notifiable }
                if (w != null && n != null) w to n else null
            } else {
                val w = inService.firstOrNull { ExternalBmsIdentity.normalizeUuid(it.uuid) == profile.writeUuid && it.writable }
                val n = inService.firstOrNull { ExternalBmsIdentity.normalizeUuid(it.uuid) == profile.notifyUuid && it.notifiable }
                if (w != null && n != null) w to n else null
            }
            if (pair != null) {
                val key = ExternalBmsIdentity.normalizeUuid(pair.first.serviceUuid) + "/" +
                    ExternalBmsIdentity.normalizeUuid(pair.first.uuid) + "->" +
                    ExternalBmsIdentity.normalizeUuid(pair.second.uuid)
                if (seen.add(key)) out += pair
            }
        }
        return out
    }

    private fun saveRemembered(device: DeviceExternalDevice) {
        defaults.setObject(device.id + "|" + device.name + "|" + device.family.name, forKey = KEY_EXTERNAL_REMEMBERED)
        defaults.synchronize()
    }

    private fun loadRemembered(): DeviceExternalDevice? {
        val raw = defaults.stringForKey(KEY_EXTERNAL_REMEMBERED).orEmpty()
        val parts = raw.split("|")
        if (parts.size < 3 || parts[0].isBlank()) return null
        val family = DeviceExternalFamily.entries.firstOrNull { it.name == parts[2] } ?: DeviceExternalFamily.UNKNOWN
        return DeviceExternalDevice(parts[0], parts[1], family)
    }

    private companion object {
        private const val KEY_EXTERNAL_REMEMBERED = "zeehocoui.external.remembered.v1"
        private val BMS_KNOWN_SERVICES = listOf("FFE0", "FF00", "FEE9", "FA00")
        private val RECONNECT_DELAYS_MS = longArrayOf(3_000L, 6_000L, 12_000L, 20_000L, 30_000L, 30_000L)
    }
}

private class GpsSpeedDelegate(
    private val onSpeedKph: (Double) -> Unit,
) : NSObject(), CLLocationManagerDelegateProtocol {
    override fun locationManager(manager: CLLocationManager, didUpdateLocations: List<*>) {
        val loc = didUpdateLocations.lastOrNull() as? CLLocation ?: return
        val mps = loc.speed
        if (mps.isFinite() && mps >= 0.0) onSpeedKph(mps * 3.6)
    }

    override fun locationManagerDidChangeAuthorization(manager: CLLocationManager) {
        if (manager.authorizationStatus == kCLAuthorizationStatusAuthorizedAlways ||
            manager.authorizationStatus == kCLAuthorizationStatusAuthorizedWhenInUse
        ) manager.startUpdatingLocation()
    }
}

private class BinaryPickerDelegate(
    private val onDone: (NSURL?) -> Unit,
) : NSObject(), UIDocumentPickerDelegateProtocol {
    override fun documentPicker(controller: UIDocumentPickerViewController, didPickDocumentsAtURLs: List<*>) {
        onDone(didPickDocumentsAtURLs.firstOrNull() as? NSURL)
    }
    override fun documentPickerWasCancelled(controller: UIDocumentPickerViewController) {
        onDone(null)
    }
}private fun ByteArray.toHex(): String = joinToString("") { b -> val v = b.toInt() and 0xff; "0123456789abcdef"[v ushr 4].toString() + "0123456789abcdef"[v and 0x0f] }
private fun hexToBytes(hex: String): ByteArray? {
    val clean = hex.trim()
    if (clean.length % 2 != 0) return null
    val out = ByteArray(clean.length / 2)
    for (i in out.indices) {
        val hi = clean[i * 2].digitToIntOrNull(16) ?: return null
        val lo = clean[i * 2 + 1].digitToIntOrNull(16) ?: return null
        out[i] = ((hi shl 4) or lo).toByte()
    }
    return out
}
