@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class, kotlinx.cinterop.BetaInteropApi::class)

package io.github.lswlc33.zeehocoui.platform

import androidx.compose.foundation.Image
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.UIKitView
import io.github.lswlc33.zeehocoui.data.*
import io.github.lswlc33.zeehocoui.projection.ProjectionContent
import io.github.lswlc33.zeehocoui.resources.Res
import io.github.lswlc33.zeehocoui.ui.MediaHomeWallpaperHost
import io.github.lswlc33.zeehocoui.ui.ProjectionHudState
import io.ktor.client.HttpClient
import io.ktor.client.request.get
import io.ktor.client.statement.readRawBytes
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.usePinned
import kotlinx.cinterop.useContents
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.*
import org.jetbrains.skia.Image as SkiaImage
import platform.AVFoundation.*
import platform.AVFAudio.AVAudioPlayer
import platform.CoreGraphics.*
import platform.CoreMedia.CMTimeMake
import platform.CoreMedia.CMTimeRangeMake
import platform.Foundation.*
import platform.NetworkExtension.NEHotspotConfiguration
import platform.NetworkExtension.NEHotspotConfigurationManager
import platform.UIKit.*
import platform.UniformTypeIdentifiers.UTTypeAudio
import platform.UniformTypeIdentifiers.UTTypeData
import platform.UniformTypeIdentifiers.UTTypeImage
import platform.WebKit.WKWebView
import platform.WebKit.WKWebViewConfiguration
import kotlin.coroutines.resume

/**
 * iOS implementation of [MediaHostPort]:
 * - Persists vehicle artwork selection (2D/3D, official/repo preset, paintColor, paintFinish) per VIN in NSUserDefaults.
 * - Renders 2D vehicle artwork with Skia ImageBitmap (remote official or local cached bytes).
 * - Renders 3D GLB vehicle models inside a transparent native [WKWebView] using model-viewer,
 *   including live real-time vehicle paint color & finish updates.
 * - Supports clipboard copy and opening the vehicle artwork feedback form.
 */
public class IosMediaHostPort(
    private val repository: AppRepository,
    private val client: HttpClient,
    private val presenter: () -> UIViewController? = { null },
    private val screenCast: IosScreenCastDelegate? = null,
    private val carPlay: IosCarPlayBridge? = null,
) : MediaHostPort {
    override val capabilities: Set<MediaCapability> = setOf(
        MediaCapability.Files,
        MediaCapability.Playback,
        MediaCapability.AudioEditing,
        MediaCapability.WallpaperRendering,
        MediaCapability.HomeWallpaper,
        MediaCapability.VehicleArtwork,
        MediaCapability.SoundTransfer,
        MediaCapability.WallpaperTransfer,
    ) + (if (screenCast?.targetAvailable == true) setOf(MediaCapability.ScreenCast) else emptySet()) +
        (if (screenCast != null) setOf(MediaCapability.NavigationProjection) else emptySet())

    private val bleSound = IosBleTransport()
    private val documentPicker = IosMediaDocumentPicker(presenter)
    private var previewPlayer: AVAudioPlayer? = null
    private var previewFile: NSURL? = null
    private var audioOperationSerial = 0L
    private var homeOperationSerial = 0L
    private var carWithinModel = "ZEEHO"
    private var carWithinSerial = 0L
    private var carWithinHost = "192.168.0.1"
    private var carWithinConnected = false
    private var carWithinConnecting = false
    private var carWithinSource = false
    private var carWithinOutput = false
    private var navigationRunning = false
    private var lastNavConnected = false
    private var lastNavLogCount = 0
    private var carWithinPort = IosMeterNetworkClient.DEFAULT_PXC_PORT
    private var carWithinError = ""
    private var castNetwork = IosCastNetwork("192.168.0.1", "", "", "ZEEHO")
    private var castWifiVerified = false
    private var castBroadcastProbed = false
    private var castLastProbeAtMs = 0L
    private val castLogs = mutableListOf<String>()

    private data class IosCastNetwork(
        val host: String,
        val ssid: String,
        val password: String,
        val modelId: String,
    ) {
        val profileReady: Boolean get() =
            ssid.encodeToByteArray().size in 1..32 && password.encodeToByteArray().size in 8..63 &&
                '\u0000' !in ssid && '\u0000' !in password
    }

    private data class CarWithinProfile(
        val id: String,
        val width: Int,
        val height: Int,
        val fps: Int,
        val bitrate: Int,
        val transport: String,
    )

    private fun carWithinProfile(): CarWithinProfile = when (carWithinModel) {
        "ZEEHO_AE5I" -> CarWithinProfile(carWithinModel, 1024, 600, 25, 3_750_000, "ZEEHO_TCP")
        "ZEEHO_AE4I", "ZEEHO_AE6" -> CarWithinProfile(carWithinModel, 2048, 968, 25, 8_000_000, "ZEEHO_TCP")
        "ZEEHO_AE3" -> CarWithinProfile(carWithinModel, 1600, 770, 25, 6_000_000, "ZEEHO_TCP")
        "ZEEHO_SEPLUS" -> CarWithinProfile(carWithinModel, 800, 480, 25, 2_500_000, "ZEEHO_SE_PLUS_TCP")
        "ZEEHO_AE2" -> CarWithinProfile(carWithinModel, 1024, 480, 25, 2_500_000, "ZEEHO_AE2_TCP")
        else -> CarWithinProfile("ZEEHO", 1024, 480, 25, 2_500_000, "ZEEHO_TCP")
    }

    private companion object {
        const val AUDIO_PICK_LIMIT = 10 * 1024 * 1024
        const val IMAGE_PICK_LIMIT = 24 * 1024 * 1024
        const val MODEL_PICK_LIMIT = 20 * 1024 * 1024
        const val IOS_SOUND_MAX_PAYLOAD = 65_000
        const val IMAGE_PIXEL_LIMIT = 32_000_000L
        const val RENDER_PIXEL_LIMIT = 16_000_000L
        const val RENDER_EDGE_LIMIT = 4096
        const val OUTPUT_IMAGE_LIMIT = 8 * 1024 * 1024
        const val AUDIO_OUTPUT_LIMIT = 200_000
        const val HOME_IMAGE_LIMIT = 24 * 1024 * 1024
        const val HOME_FILE = "home-wallpaper.img"
        const val HOME_PREF = "zeehocoui.ios.home_wallpaper.v1"
        const val CARWITHIN_CONTROL_PORT = 10922
        const val CARWITHIN_STATUS_PORT = 10930
        const val CARWITHIN_HEARTBEAT_SECONDS = 1
        const val CARWITHIN_MIRROR_CONTROL = 0x00020590
        const val CARWITHIN_MIRROR_START = 1
        const val CARWITHIN_MIRROR_STOP = 0
        const val IOS_PROJECTION_PREFS = "zeehocoui.ios.projection.settings.v1"
    }

    private val defaults = NSUserDefaults.standardUserDefaults
    private val json = Json { ignoreUnknownKeys = true }

    override val usesSystemScreenCastPicker: Boolean get() = screenCast?.targetAvailable == true

    @Composable
    override fun ScreenCastPicker(modifier: Modifier) {
        val delegate = screenCast ?: return
        UIKitView(modifier = modifier, factory = { delegate.pickerView }, update = {})
    }
    private val mutable = MutableStateFlow(MediaHostSnapshot())
    override val snapshot: StateFlow<MediaHostSnapshot> = mutable.asStateFlow()

    private fun normVin(vin: String): String = vin.trim().uppercase()
    private fun artworkPrefKey(vin: String): String = "zeehocoui.ios.vehicle_artwork.v1." + normVin(vin)

    private fun artworkDir(): NSURL? {
        val parent = NSFileManager.defaultManager.URLsForDirectory(
            NSApplicationSupportDirectory,
            inDomains = NSUserDomainMask,
        ).firstOrNull() as? NSURL ?: return null
        val dir = parent.URLByAppendingPathComponent("coui-vehicle-art-v1", isDirectory = true) ?: return null
        NSFileManager.defaultManager.createDirectoryAtURL(dir, withIntermediateDirectories = true, attributes = null, error = null)
        return dir
    }

    private fun localAssetUrl(vin: String, channel3d: Boolean): NSURL? {
        val ext = if (channel3d) "glb" else "img"
        return artworkDir()?.URLByAppendingPathComponent(normVin(vin) + "." + ext, isDirectory = false)
    }

    private fun readChoice(vin: String, official3d: String): MediaArtworkChoice {
        val raw = defaults.stringForKey(artworkPrefKey(vin))
        if (raw.isNullOrBlank()) {
            return MediaArtworkChoice(channel3d = official3d.isNotBlank(), source = "default")
        }
        val obj = runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull()
            ?: return MediaArtworkChoice(channel3d = official3d.isNotBlank(), source = "default")
        return MediaArtworkChoice(
            channel3d = (obj["channel3d"] as? JsonPrimitive)?.booleanOrNull ?: official3d.isNotBlank(),
            source = obj.text("source").ifBlank { "default" },
            name = obj.text("name"),
            id = obj.text("id"),
            file = obj.text("file"),
            url = obj.text("url"),
            paintColor = obj.text("paintColor"),
            paintFinish = obj.text("paintFinish").ifBlank { "gloss" },
        )
    }

    override fun createResourceClient(): HttpClient = createIosHttpClient()
    override fun createFirmwareClient(): HttpClient = createIosHttpClient(resourceSeconds = 900)

    override suspend fun pick(kind: MediaAssetKind): MediaAsset? = withContext(Dispatchers.Default) {
        val types = when (kind) {
            MediaAssetKind.Audio -> listOf(UTTypeAudio)
            MediaAssetKind.Image -> listOf(UTTypeImage)
            MediaAssetKind.Model -> listOf(UTTypeData)
        }
        val url = documentPicker.pick(types) ?: return@withContext null
        val scoped = runCatching { url.startAccessingSecurityScopedResource() }.getOrDefault(false)
        var bytes: ByteArray? = null
        try {
            val limit = when (kind) {
                MediaAssetKind.Audio -> AUDIO_PICK_LIMIT
                MediaAssetKind.Image -> IMAGE_PICK_LIMIT
                MediaAssetKind.Model -> MODEL_PICK_LIMIT
            }
            bytes = runCatching { iosReadBounded(url, limit) }.getOrNull() ?: return@withContext null
            val source = bytes ?: return@withContext null
            if (source.isEmpty()) return@withContext null
            val name = (url.lastPathComponent ?: "file.bin").take(120)
            val mime = when (kind) {
                MediaAssetKind.Audio -> "audio/*"
                MediaAssetKind.Image -> "image/*"
                MediaAssetKind.Model -> "model/gltf-binary"
            }
            var duration = 0L
            var width = 0
            var height = 0
            when (kind) {
                MediaAssetKind.Audio -> {
                    val player = runCatching { AVAudioPlayer(data = source.iosData(), error = null) }.getOrNull()
                        ?: return@withContext null
                    val seconds = player.duration
                    if (!seconds.isFinite() || seconds <= 0.0 || seconds > 300.0) return@withContext null
                    duration = (seconds * 1000.0).toLong().coerceIn(1L, 300_000L)
                }
                MediaAssetKind.Image -> {
                    val size = iosEncodedImageSize(source) ?: return@withContext null
                    width = size.first
                    height = size.second
                    if (width.toLong() * height.toLong() > IMAGE_PIXEL_LIMIT) return@withContext null
                }
                MediaAssetKind.Model -> {
                    if (source.size < 12 || !source.copyOfRange(0, 4).contentEquals(byteArrayOf(0x67, 0x6c, 0x54, 0x46))) {
                        return@withContext null
                    }
                }
            }
            MediaAsset(name, mime, source.copyOf(), "ios.document", duration, width, height)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } finally {
            bytes?.fill(0)
            if (scoped) runCatching { url.stopAccessingSecurityScopedResource() }
        }
    }

    override suspend fun prepareAudio(asset: MediaAsset, startMs: Long, endMs: Long): MediaAsset? = withContext(Dispatchers.Default) {
        val source = asset.bytes.copyOf()
        var input: NSURL? = null
        var output: NSURL? = null
        try {
            if (source.isEmpty() || source.size > AUDIO_PICK_LIMIT) return@withContext null
            val player = runCatching { AVAudioPlayer(data = source.iosData(), error = null) }.getOrNull()
                ?: return@withContext null
            val seconds = player.duration
            if (!seconds.isFinite() || seconds <= 0.0 || seconds > 300.0) return@withContext null
            val durationMs = (seconds * 1000.0).toLong().coerceIn(1L, 300_000L)
            if (startMs < 0 || endMs <= startMs || endMs > durationMs || endMs - startMs > 60_000L) return@withContext null
            if (startMs == 0L && endMs == durationMs && source.size <= AUDIO_OUTPUT_LIMIT) {
                return@withContext MediaAsset(asset.name, asset.mime, source.copyOf(), asset.sourceRef, durationMs)
            }
            val dir = NSURL.fileURLWithPath(NSTemporaryDirectory(), isDirectory = true)
            input = dir.URLByAppendingPathComponent("coui-audio-in-" + IosAppPlatform().randomId() + ".audio")
            output = dir.URLByAppendingPathComponent("coui-audio-out-" + IosAppPlatform().randomId() + ".m4a")
            val inUrl = input ?: return@withContext null
            val outUrl = output ?: return@withContext null
            if (!source.iosData().writeToURL(inUrl, options = NSDataWritingAtomic, error = null)) return@withContext null
            val sourceAsset = AVURLAsset.URLAssetWithURL(inUrl, options = null)
            val exporter = AVAssetExportSession(sourceAsset, presetName = AVAssetExportPresetAppleM4A)
                ?: return@withContext null
            exporter.outputURL = outUrl
            exporter.outputFileType = AVFileTypeAppleM4A
            exporter.timeRange = CMTimeRangeMake(CMTimeMake(startMs, 1000), CMTimeMake(endMs - startMs, 1000))
            val serial = ++audioOperationSerial
            val completed = suspendCancellableCoroutine<Boolean> { continuation ->
                continuation.invokeOnCancellation { exporter.cancelExport() }
                exporter.exportAsynchronouslyWithCompletionHandler {
                    if (continuation.isActive) continuation.resume(exporter.status == AVAssetExportSessionStatusCompleted)
                }
            }
            if (!completed || serial != audioOperationSerial) return@withContext null
            val encoded = runCatching { iosReadBounded(outUrl, AUDIO_OUTPUT_LIMIT) }.getOrNull() ?: return@withContext null
            if (encoded.isEmpty() || encoded.size > AUDIO_OUTPUT_LIMIT) {
                encoded.fill(0)
                return@withContext null
            }
            MediaAsset("audio.m4a", "audio/mp4", encoded, durationMs = endMs - startMs)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } finally {
            source.fill(0)
            input?.let(::iosRemoveBestEffort)
            output?.let(::iosRemoveBestEffort)
        }
    }

    override suspend fun renderWallpaper(asset: MediaAsset, spec: MediaRasterSpec): MediaAsset? = withContext(Dispatchers.Default) {
        if (asset.bytes.isEmpty() || asset.bytes.size > IMAGE_PICK_LIMIT ||
            spec.width !in 1..RENDER_EDGE_LIMIT || spec.height !in 1..RENDER_EDGE_LIMIT ||
            spec.width.toLong() * spec.height.toLong() > RENDER_PIXEL_LIMIT || !spec.zoom.isFinite() ||
            !spec.panX.isFinite() || !spec.panY.isFinite()) return@withContext null
        val encoded = asset.bytes.copyOf()
        try {
            val dimensions = iosEncodedImageSize(encoded) ?: return@withContext null
            val source = UIImage(data = encoded.iosData()) ?: return@withContext null
            val sourceSize = source.size.useContents { width to height }
            if (sourceSize.first <= 0.0 || sourceSize.second <= 0.0 ||
                dimensions.first.toLong() * dimensions.second.toLong() > IMAGE_PIXEL_LIMIT) return@withContext null
            val scale = maxOf(spec.width / sourceSize.first, spec.height / sourceSize.second) * spec.zoom.coerceIn(1f, 4f)
            val drawWidth = sourceSize.first * scale
            val drawHeight = sourceSize.second * scale
            val left = (spec.width - drawWidth) / 2.0 + spec.panX.coerceIn(-1f, 1f) * (drawWidth - spec.width) / 2.0
            val top = (spec.height - drawHeight) / 2.0 + spec.panY.coerceIn(-1f, 1f) * (drawHeight - spec.height) / 2.0
            UIGraphicsBeginImageContextWithOptions(CGSizeMake(spec.width.toDouble(), spec.height.toDouble()), true, 1.0)
            val rendered = try {
                source.drawInRect(CGRectMake(left, top, drawWidth, drawHeight))
                UIGraphicsGetImageFromCurrentImageContext()
            } finally {
                UIGraphicsEndImageContext()
            } ?: return@withContext null
            val data = if (spec.png) UIImagePNGRepresentation(rendered) else UIImageJPEGRepresentation(rendered, 0.9)
            val output = data?.iosBytes(OUTPUT_IMAGE_LIMIT) ?: return@withContext null
            if (output.isEmpty()) {
                output.fill(0)
                return@withContext null
            }
            MediaAsset(if (spec.png) "wallpaper.png" else "wallpaper.jpg", if (spec.png) "image/png" else "image/jpeg", output, width = spec.width, height = spec.height)
        } catch (_: Exception) {
            null
        } finally {
            encoded.fill(0)
        }
    }

    override suspend fun decodeImage(bytes: ByteArray): ImageBitmap? = withContext(Dispatchers.Default) {
        if (bytes.isEmpty() || bytes.size > IMAGE_PICK_LIMIT) return@withContext null
        val size = iosEncodedImageSize(bytes) ?: return@withContext null
        if (size.first.toLong() * size.second.toLong() > IMAGE_PIXEL_LIMIT) return@withContext null
        runCatching { SkiaImage.makeFromEncoded(bytes).toComposeImageBitmap() }.getOrNull()
    }

    override suspend fun previewAudio(asset: MediaAsset): Boolean = withContext(Dispatchers.Main.immediate) {
        stopPreview()
        if (asset.bytes.isEmpty() || asset.bytes.size > AUDIO_PICK_LIMIT) return@withContext false
        val file = NSURL.fileURLWithPath(NSTemporaryDirectory(), isDirectory = true)
            .URLByAppendingPathComponent("coui-audio-preview-" + IosAppPlatform().randomId() + ".audio") ?: return@withContext false
        val bytes = asset.bytes.copyOf()
        try {
            if (!bytes.iosData().writeToURL(file, options = NSDataWritingAtomic, error = null)) return@withContext false
            val player = AVAudioPlayer(contentsOfURL = file, error = null) ?: return@withContext false
            if (!player.prepareToPlay() || !player.play()) return@withContext false
            previewFile = file
            previewPlayer = player
            true
        } catch (_: Exception) {
            false
        } finally {
            bytes.fill(0)
            if (previewPlayer == null) iosRemoveBestEffort(file)
        }
    }

    override fun stopPreview() {
        previewPlayer?.let { player ->
            runCatching { if (player.isPlaying()) player.stop() }
            player.delegate = null
        }
        previewPlayer = null
        previewFile?.let(::iosRemoveBestEffort)
        previewFile = null
    }

    private fun homeDir(): NSURL? {
        val parent = NSFileManager.defaultManager.URLsForDirectory(NSApplicationSupportDirectory, NSUserDomainMask).firstOrNull() as? NSURL ?: return null
        return runCatching { iosProtectedDirectory(parent, "coui-home-wallpaper-v1") }.getOrNull()
    }

    private fun homeImageUrl(): NSURL? = homeDir()?.URLByAppendingPathComponent(HOME_FILE, isDirectory = false)

    private suspend fun readHomeImage(): ImageBitmap? = withContext(Dispatchers.Default) {
        val url = homeImageUrl() ?: return@withContext null
        val bytes = runCatching { iosReadBounded(url, HOME_IMAGE_LIMIT) }.getOrNull() ?: return@withContext null
        try {
            val size = iosEncodedImageSize(bytes) ?: return@withContext null
            if (size.first.toLong() * size.second.toLong() > IMAGE_PIXEL_LIMIT) return@withContext null
            runCatching { SkiaImage.makeFromEncoded(bytes).toComposeImageBitmap() }.getOrNull()
        } finally {
            bytes.fill(0)
        }
    }

    override suspend fun loadAppearance(identity: AppFeatureIdentity?) {
        val enabled = defaults.boolForKey(HOME_PREF + ".enabled")
        val imageName = defaults.stringForKey(HOME_PREF + ".name").orEmpty()
        val image = if (enabled && imageName == HOME_FILE) readHomeImage() else null
        val home = MediaHomeAppearance(enabled && image != null, defaults.doubleForKey(HOME_PREF + ".alpha").toFloat().takeIf { it > 0f } ?: 1f,
            defaults.boolForKey(HOME_PREF + ".blur"), if (image != null) HOME_FILE else "")
        val artwork = if (identity != null && repository.featureIdentityCurrent(identity)) {
            val raw = repository.state.value.responses["vehicle_home"]?.data as? JsonObject
            readChoice(identity.vin, raw?.text("vehiclePic3dUrl")?.trim().orEmpty())
        } else null
        mutable.update { old -> old.copy(home = home, homeImage = image, homeRevision = old.homeRevision + 1,
            artwork = artwork ?: old.artwork, artworkRevision = if (artwork != null) old.artworkRevision + 1 else old.artworkRevision) }
    }

    override suspend fun saveHomeAppearance(value: MediaHomeAppearance, image: MediaAsset?, remove: Boolean): Boolean = withContext(Dispatchers.Default) {
        val serial = ++homeOperationSerial
        try {
            if (image != null) {
                if (image.bytes.size !in 1..HOME_IMAGE_LIMIT || iosEncodedImageSize(image.bytes) == null) return@withContext false
                val url = homeImageUrl() ?: return@withContext false
                val bytes = image.bytes.copyOf()
                try {
                    if (!bytes.iosData().writeToURL(url, options = NSDataWritingAtomic or NSDataWritingFileProtectionComplete, error = null)) return@withContext false
                } finally { bytes.fill(0) }
            } else if (remove) {
                homeImageUrl()?.let(::iosRemoveBestEffort)
            }
            if (serial != homeOperationSerial) return@withContext false
            val retainedImage = !remove && image == null && defaults.stringForKey(HOME_PREF + ".name") == HOME_FILE && homeImageUrl()?.let { NSFileManager.defaultManager.fileExistsAtPath(it.path ?: "") } == true
            val hasImage = image != null || retainedImage
            defaults.setBool(value.enabled && hasImage, forKey = HOME_PREF + ".enabled")
            defaults.setDouble(value.alpha.coerceIn(0f, 1f).toDouble(), forKey = HOME_PREF + ".alpha")
            defaults.setBool(value.blur, forKey = HOME_PREF + ".blur")
            defaults.setObject(if (hasImage) HOME_FILE else "", forKey = HOME_PREF + ".name")
            defaults.synchronize()
            loadAppearance(repository.captureFeatureIdentity())
            true
        } catch (_: Exception) { false }
    }

    private fun iosEncodedImageSize(bytes: ByteArray): Pair<Int, Int>? = runCatching {
        val image = SkiaImage.makeFromEncoded(bytes)
        val width = image.width
        val height = image.height
        if (width > 0 && height > 0 && width.toLong() * height.toLong() <= IMAGE_PIXEL_LIMIT) {
            width to height
        } else null
    }.getOrNull()


    @Composable
    override fun HomeWallpaper(modifier: Modifier, content: @Composable () -> Unit) {
        val appearance by snapshot.collectAsState()
        LaunchedEffect(Unit) { loadAppearance(repository.captureFeatureIdentity()) }
        MediaHomeWallpaperHost(appearance.home, appearance.homeImage, modifier, content)
    }

    override suspend fun saveArtwork(
        identity: AppFeatureIdentity,
        value: MediaArtworkChoice,
        asset: MediaAsset?,
    ): Boolean {
        if (!repository.featureIdentityCurrent(identity)) return false
        val vin = normVin(identity.vin)
        if (vin.isEmpty()) return false
        if (asset != null && asset.bytes.isNotEmpty()) {
            if (value.source != "custom" && value.source != "preset") return false
            val limit = if (value.channel3d) MODEL_PICK_LIMIT else IMAGE_PICK_LIMIT
            if (asset.bytes.size > limit) return false
            val url = localAssetUrl(vin, value.channel3d) ?: return false
            try {
                iosWriteProtected(url, asset.bytes)
            } catch (_: Exception) {
                return false
            }
            // A previous 2D/3D local file for the same VIN must not remain selectable after switching.
            localAssetUrl(vin, !value.channel3d)?.let(::iosRemoveBestEffort)
        } else if (value.source == "custom") {
            // A custom choice without bytes can only refer to an already stored file for this VIN.
            val url = localAssetUrl(vin, value.channel3d)
            if (url?.path?.let { NSFileManager.defaultManager.fileExistsAtPath(it) } != true) return false
        }
        val obj = buildJsonObject {
            put("channel3d", value.channel3d)
            put("source", value.source)
            put("name", value.name)
            put("id", value.id)
            put("file", value.file)
            put("url", value.url)
            put("paintColor", value.paintColor)
            put("paintFinish", value.paintFinish.ifBlank { "gloss" })
        }
        defaults.setObject(obj.toString(), forKey = artworkPrefKey(vin))
        defaults.synchronize()
        mutable.update { it.copy(artwork = value, artworkRevision = it.artworkRevision + 1) }
        return true
    }

    override suspend fun scanSound(identity: AppFeatureIdentity): Boolean {
        if (!repository.featureIdentityCurrent(identity)) return false
        if (!bleSound.isAuthorized()) {
            bleSound.requestAuthorizationIfNeeded(true)
            mutable.update { it.copy(sound = buildJsonObject { put("state", "error"); put("reason", "permission_required") }) }
            return false
        }
        if (!bleSound.waitForPoweredOn()) {
            mutable.update { it.copy(sound = buildJsonObject { put("state", "error"); put("reason", "bluetooth_unavailable") }) }
            return false
        }
        val found = LinkedHashMap<String, JsonObject>()
        mutable.update { it.copy(sound = buildJsonObject { put("scanning", true); put("state", "scanning") }) }
        try {
            val started = bleSound.startScan(listOf(ZeehoBleUuids.BLE2_SOUND_SERVICE)) { dev ->
                found[dev.id] = buildJsonObject {
                    put("address", dev.id)
                    put("name", dev.name)
                    put("rssi", dev.rssi)
                }
            }
            if (!started) return false
            delay(12_000L)
            if (!repository.featureIdentityCurrent(identity)) return false
        } finally {
            bleSound.stopScan()
            mutable.update { snap ->
                snap.copy(sound = buildJsonObject {
                    put("scanning", false)
                    put("state", "idle")
                    put("devices", buildJsonArray { found.values.forEach { add(it) } })
                })
            }
        }
        return true
    }

    override suspend fun sendSound(
        identity: AppFeatureIdentity,
        address: String,
        deviceName: String,
        audioNo: Int,
        payload: ByteArray,
    ): Boolean {
        if (!repository.featureIdentityCurrent(identity) || payload.isEmpty() || payload.size > IOS_SOUND_MAX_PAYLOAD) return false
        if (audioNo !in 1..255) return false
        val mac = address.trim().replace('-', ':').uppercase()
        if (!Regex("[0-9A-F]{2}(:[0-9A-F]{2}){5}").matches(mac)) return false
        // CoreBluetooth exposes random UUIDs, not MAC addresses. Only a scanned peripheral id can be used.
        val peripheral = bleSound.findPeripheral(address) ?: bleSound.findPeripheral(mac) ?: return false
        val acked = CompletableDeferred<Boolean>()
        val chars = try {
            bleSound.connect(
                peripheral = peripheral,
                timeoutMs = 15_000L,
                onNotify = { uuid, bytes ->
                    if (iosSoundAckResult(bytes) >= 0) acked.complete(iosSoundAckResult(bytes) == 0)
                },
            )
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
        if (chars.isNullOrEmpty()) {
            mutable.update { it.copy(sound = buildJsonObject { put("state", "error"); put("reason", "connect_failed") }) }
            return false
        }
        try {
            bleSound.enableNotify(ZeehoBleUuids.NOTIFY_CHAR, serviceUuid = ZeehoBleUuids.BLE2_SOUND_SERVICE)
            val frame = iosSoundFrame(audioNo, payload)
            val chunkSize = 200
            var offset = 0
            while (offset < frame.size) {
                if (!repository.featureIdentityCurrent(identity)) return false
                val end = (offset + chunkSize).coerceAtMost(frame.size)
                val ok = bleSound.write(ZeehoBleUuids.WRITE_CHAR, frame.copyOfRange(offset, end), withResponse = true, serviceUuid = ZeehoBleUuids.BLE2_SOUND_SERVICE)
                if (!ok) {
                    mutable.update { it.copy(sound = buildJsonObject { put("state", "error"); put("reason", "write_failed") }) }
                    return false
                }
                offset = end
                if (offset < frame.size) delay(90L)
            }
            val acknowledged = withTimeoutOrNull(20_000L) { acked.await() } == true
            if (!acknowledged) {
                mutable.update { it.copy(sound = buildJsonObject { put("state", "error"); put("reason", "response_timeout") }) }
                return false
            }
            if (!repository.featureIdentityCurrent(identity)) return false
            mutable.update { it.copy(sound = buildJsonObject { put("state", "done"); put("reason", "vehicle_acked") }) }
            return true
        } finally {
            bleSound.disconnect()
        }
    }

    private fun iosSoundFrame(audioNo: Int, payload: ByteArray): ByteArray {
        val bodySize = 5 + payload.size
        val frame = ByteArray(5 + bodySize + 2)
        frame[0] = 0xAB.toByte()
        frame[1] = 0xCD.toByte()
        frame[2] = 0x13
        frame[3] = (bodySize and 0xFF).toByte()
        frame[4] = ((bodySize shr 8) and 0xFF).toByte()
        frame[5] = 0
        frame[6] = 0
        frame[7] = ((payload.size shr 8) and 0xFF).toByte()
        frame[8] = (payload.size and 0xFF).toByte()
        frame[9] = audioNo.toByte()
        payload.copyInto(frame, 10)
        var sum = 0
        for (index in 2 until 5 + bodySize) sum = (sum + (frame[index].toInt() and 0xFF)) and 0xFF
        frame[frame.size - 2] = sum.toByte()
        frame[frame.size - 1] = 0xCF.toByte()
        return frame
    }

    private fun iosSoundAckResult(bytes: ByteArray): Int {
        if (bytes.size < 8) return -1
        if ((bytes[0].toInt() and 0xFF) != 0xAB || (bytes[1].toInt() and 0xFF) != 0xCD) return -1
        if ((bytes[2].toInt() and 0xFF) != 0x93 || (bytes[bytes.size - 1].toInt() and 0xFF) != 0xCF) return -1
        val rawLen = ((bytes[4].toInt() and 0xFF) shl 8) or (bytes[3].toInt() and 0xFF)
        if (5 + rawLen + 2 != bytes.size || rawLen < 1) return -1
        var sum = 0
        for (index in 2 until 5 + rawLen) sum = (sum + (bytes[index].toInt() and 0xFF)) and 0xFF
        if (sum != (bytes[bytes.size - 2].toInt() and 0xFF)) return -1
        return bytes[5].toInt() and 0xFF
    }

    private data class CarWithinNetwork(val host: String, val ssid: String, val password: String, val port: Int)

    private fun carWithinNetwork(): CarWithinNetwork {
        val home = repository.state.value.responses["vehicle_home"]?.data as? JsonObject ?: JsonObject(emptyMap())
        val raw = home.text("wifiAddress")
        val values = raw.substringAfter('?', "").split('&', ';').mapNotNull { part ->
            val at = part.indexOf('=')
            if (at <= 0) null else part.substring(0, at).trim().lowercase() to part.substring(at + 1).trim()
        }.toMap()
        val host = home.text("wifiHost", "instrumentIp", "ipAddress", "localIp").ifBlank {
            values["host"] ?: values["ip"] ?: "192.168.0.1"
        }
        val ssid = home.text("wifiSsid", "ssid").ifBlank { values["ssid"].orEmpty() }
        val password = home.text("wifiPassword", "password", "wifiPwd").ifBlank {
            values["password"] ?: values["pwd"].orEmpty()
        }
        val port = home.text("wifiPort", "port").toIntOrNull() ?: IosMeterNetworkClient.DEFAULT_PXC_PORT
        return CarWithinNetwork(host, ssid, password, port)
    }

    private fun updateCarWithin(error: String = carWithinError) {
        val network = carWithinNetwork()
        val profile = carWithinProfile()
        mutable.update { old -> old.copy(carLife = buildJsonObject {
            put("model", profile.id)
            put("modelTitle", profile.id)
            put("profileModelId", profile.id)
            put("width", profile.width)
            put("height", profile.height)
            put("fps", profile.fps)
            put("bitrate", profile.bitrate)
            put("transport", profile.transport)
            put("host", carWithinHost)
            put("port", carWithinPort)
            put("controlPort", CARWITHIN_CONTROL_PORT)
            put("statusPort", CARWITHIN_STATUS_PORT)
            put("heartbeatSeconds", CARWITHIN_HEARTBEAT_SECONDS)
            put("mirrorControlType", CARWITHIN_MIRROR_CONTROL)
            put("mirrorStartControl", CARWITHIN_MIRROR_START)
            put("mirrorStopControl", CARWITHIN_MIRROR_STOP)
            val navRunning = navigationRunning && (screenCast?.isNavigationCastRunning() != false)
            val vehicleConnected = carWithinConnected || castWifiVerified || (screenCast?.isNavigationVehicleConnected() == true)
            put("connected", vehicleConnected)
            put("connecting", carWithinConnecting)
            put("carLifeRunning", carWithinSource)
            put("outputRunning", carWithinOutput)
            put("navigationRunning", navRunning)
            put("connection", when {
                carWithinConnecting -> "正在检查车机网络"
                vehicleConnected -> "已连接 " + network.host
                error.isNotBlank() -> "连接失败：" + error
                else -> "车机网络未连接"
            })
            put("source", if (carWithinSource) "已启动" else if (navRunning) "导航帧输出中" else "未启动")
            put("output", if (carWithinOutput || navRunning) "投送中" else "未投送")
            put("preview", if (navRunning) "ios_mapkit_offscreen" else "unavailable_ios_replaykit_decoder")
            put("pagePreview", navRunning)
            put("fullscreen", navRunning)
            put("pip", false)
            put("ssid", network.ssid)
            put("credentialReady", network.ssid.isNotBlank() && network.password.isNotBlank())
            put("error", error)
            put("models", buildJsonArray {
                listOf("ZEEHO", "ZEEHO_AE5I", "ZEEHO_AE4I", "ZEEHO_AE6", "ZEEHO_AE3", "ZEEHO_SEPLUS", "ZEEHO_AE2").forEach { id ->
                    add(buildJsonObject { put("id", id); put("title", id) })
                }
            })
            put("logs", buildJsonArray {
                screenCast?.navigationLogs()?.forEach { line -> add(line) }
                if (error.isNotBlank()) add("CarWithin: " + error)
            })
        }) }
    }

    private suspend fun joinCarWithinHotspot(ssid: String, password: String): Boolean =
        suspendCancellableCoroutine { continuation ->
            val configuration = NEHotspotConfiguration(sSID = ssid, passphrase = password, isWEP = false)
            NEHotspotConfigurationManager.sharedManager.applyConfiguration(configuration) { error ->
                if (continuation.isActive) continuation.resume(error == null)
            }
        }

    private fun parseCastNetwork(home: JsonObject): IosCastNetwork {
        val raw = home.text("wifiAddress")
        val query = raw.substringAfter('?', raw)
        val params = query.split('&', ';', '\n').mapNotNull { part ->
            val at = part.indexOf('=')
            if (at <= 0) null else decodeCastValue(part.substring(0, at)).trim().lowercase() to decodeCastValue(part.substring(at + 1)).trim()
        }.toMap()
        val host = home.text("wifiHost", "instrumentIp", "ipAddress", "localIp", "mmiWifiIp").ifBlank {
            params["host"] ?: params["ip"] ?: "192.168.0.1"
        }
        val ssid = home.text("wifiSsid", "ssid").ifBlank { params["ssid"] ?: params["name"] ?: "" }
        val password = home.text("wifiPassword", "password", "wifiPwd").ifBlank {
            params["pwd"] ?: params["password"] ?: params["pass"] ?: params["psk"] ?: ""
        }
        val model = params["modelid"] ?: params["channel"] ?: "ZEEHO"
        return IosCastNetwork(host, ssid, password, model.ifBlank { "ZEEHO" })
    }

    private fun decodeCastValue(value: String): String {
        if ('%' !in value && '+' !in value) return value
        val out = mutableListOf<Byte>()
        var i = 0
        while (i < value.length) {
            val c = value[i]
            if (c == '+') {
                out.add(' '.code.toByte()); i++
            } else if (c == '%' && i + 2 < value.length &&
                value[i + 1].digitToIntOrNull(16) != null && value[i + 2].digitToIntOrNull(16) != null) {
                out.add(((value[i + 1].digitToInt(16) shl 4) or value[i + 2].digitToInt(16)).toByte()); i += 3
            } else {
                out.add(c.code.toByte()); i++
            }
        }
        return out.toByteArray().decodeToString()
    }

    private fun addCastLog(line: String) {
        IosAppLog.event("screen-cast", "投屏", line)
        castLogs.add(line)
        while (castLogs.size > 30) castLogs.removeAt(0)
    }

    private suspend fun probeCast(network: IosCastNetwork, displayMode: String): Boolean {
        val hosts = listOf(network.host, "192.168.0.1", "192.168.49.1", "192.168.1.1").filter { it.isNotBlank() }.distinct()
        for (host in hosts) {
            if (IosMeterNetworkClient.probeCastStatus(host, displayMode)) return true
        }
        return false
    }

    private fun openCastWifiSettings(): Boolean {
        val wifi = NSURL.URLWithString("App-Prefs:root=WIFI")
        if (wifi != null) {
            UIApplication.sharedApplication.openURL(wifi, options = emptyMap<Any?, Any?>(), completionHandler = null)
            return true
        }
        val settings = NSURL.URLWithString(UIApplicationOpenSettingsURLString)
        if (settings != null) UIApplication.sharedApplication.openURL(settings, options = emptyMap<Any?, Any?>(), completionHandler = null)
        return settings != null
    }

    /**
     * iOS 端统一投屏入口，支持三种原生生产端：
     * 1) ReplayKit 全屏录屏推流（FullScreenMirror）；
     * 2) CarPlay 车机连接会话（LocalCarLink）；
     * 3) 原生 MapKit 离屏地图导航推流（NavigationMap，通过 MKMapSnapshotter + VideoToolbox H.264 + CastWire TCP 输出）。
     */
    override suspend fun project(
        identity: AppFeatureIdentity,
        action: String,
        content: ProjectionContent?,
        args: JsonObject,
    ): Boolean {
        if (!repository.featureIdentityCurrent(identity)) return false
        return when (content) {
            is ProjectionContent.FullScreenMirror -> screenProject(identity, action, args)
            is ProjectionContent.LocalCarLink -> carPlayProject(identity, action, args)
            is ProjectionContent.NavigationMap -> navigationProject(identity, action, content, args)
            null -> when (action) {
                "status" -> { updateCarWithin(); refreshCastStatus(args); true }
                "request-permission" -> screenProject(identity, "request-permission", args)
                "stop" -> {
                    screenCast?.stop()
                    screenCast?.stopNavigationCast()
                    navigationRunning = false
                    carPlay?.stop()
                    updateCarWithin()
                    refreshCastStatus(args)
                    true
                }
                "wifi-settings" -> openCastWifiSettings()
                else -> false
            }
        }
    }

    override suspend fun requestNavigationLocation(identity: AppFeatureIdentity): Boolean =
        repository.featureIdentityCurrent(identity)

    @Composable
    override fun navigationSpeedKph(identity: AppFeatureIdentity): Double? {
        val delegate = screenCast ?: return null
        val speed by produceState<Double?>(initialValue = null, identity, delegate) {
            while (true) {
                val raw = delegate.navigationSpeedKph()
                value = if (raw.isFinite() && raw >= 0.0) raw else null
                // 同步原生推流引擎的连接状态与日志到共享快照，确保车机接入后界面及时刷新
                if (navigationRunning) {
                    val runningNow = delegate.isNavigationCastRunning()
                    val connectedNow = delegate.isNavigationVehicleConnected()
                    val logCount = delegate.navigationLogs().size
                    if (!runningNow || connectedNow != lastNavConnected || logCount != lastNavLogCount) {
                        navigationRunning = runningNow
                        lastNavConnected = connectedNow
                        lastNavLogCount = logCount
                        updateCarWithin()
                    }
                }
                delay(500L)
            }
        }
        return speed
    }

    override fun updateNavigationHud(identity: AppFeatureIdentity, view: ProjectionHudState) {
        val delegate = screenCast ?: return
        if (!navigationRunning || !repository.featureIdentityCurrent(identity)) return
        val payload = buildJsonObject {
            put("headingMode", view.headingMode.name)
            view.phoneHeading?.let { put("phoneHeading", it) }
            put("overview", view.overview)
            view.speedText?.let { put("speedText", it) }
        }
        delegate.updateNavigationHud(payload.toString())
        updateCarWithin()
    }

    @Composable
    override fun ProjectionNavigationPreview(identity: AppFeatureIdentity?, modifier: Modifier) {
        val delegate = screenCast
        if (delegate == null) {
            Box(modifier)
            return
        }
        UIKitView(modifier = modifier, factory = { delegate.navigationPreviewView }, update = {})
    }

    private suspend fun navigationProject(
        identity: AppFeatureIdentity,
        action: String,
        content: ProjectionContent.NavigationMap,
        args: JsonObject,
    ): Boolean {
        val delegate = screenCast ?: return false
        if (!repository.featureIdentityCurrent(identity)) return false
        return when (action) {
            "status" -> {
                navigationRunning = delegate.isNavigationCastRunning()
                updateCarWithin()
                true
            }
            "start" -> {
                // 启动离屏地图导航推流前先停止全屏录屏，避免争用 10920/10921/10922 TCP 端口
                if (delegate.status() in setOf(2, 3, 4)) delegate.stop()
                val merged = buildJsonObject {
                    content.frameArgs.forEach { (k, v) -> put(k, v) }
                    args.forEach { (k, v) -> put(k, v) }
                    put("mapKind", content.mapKind.name)
                    put("cruise", content.cruise)
                    put("routeReady", content.routeReady)
                }
                val started = delegate.startNavigationCast(merged.toString())
                navigationRunning = started
                if (started) addCastLog("iOS offscreen navigation cast started")
                else addCastLog("iOS offscreen navigation cast failed to start")
                updateCarWithin()
                started
            }
            "stop" -> {
                val stopped = delegate.stopNavigationCast()
                navigationRunning = false
                addCastLog("iOS offscreen navigation cast stopped")
                updateCarWithin()
                stopped
            }
            else -> false
        }
    }

    /** Joins (manual = only verifies) the vehicle network. Starts no capture and no output. */
    override suspend fun connectProjection(identity: AppFeatureIdentity, manual: Boolean): Boolean {
        if (!repository.featureIdentityCurrent(identity)) return false
        val network = parseCastNetwork(repository.state.value.responses["vehicle_home"]?.data as? JsonObject ?: JsonObject(emptyMap()))
        if (network != castNetwork) {
            castNetwork = network
            castWifiVerified = false
            castBroadcastProbed = false
        }
        if (network.profileReady && !manual) {
            addCastLog("Cast Wi-Fi connect requested")
            joinCarWithinHotspot(network.ssid, network.password)
        }
        castWifiVerified = probeCast(network, "original")
        carWithinConnected = castWifiVerified
        addCastLog(if (castWifiVerified) "Vehicle cast probe succeeded" else "Vehicle cast probe did not answer; ready for direct listener")
        updateCastSnapshot(network)
        updateCarWithin()
        // 即便车机 Wi-Fi 尚未应答探测，也允许导航推流先在 10920/10921/10922 监听并展示本地离屏预览
        return castWifiVerified || (screenCast != null)
    }

    /** Changes one engine setting while idle. iOS owns only the instrument class. */
    override suspend fun configureProjection(identity: AppFeatureIdentity, key: String, args: JsonObject): Boolean {
        if (!repository.featureIdentityCurrent(identity)) return false
        return when (key) {
            "model" -> {
                val id = args.text("model")
                if (id.isBlank()) return false
                carWithinModel = id
                updateCarWithin()
                true
            }
            else -> false
        }
    }

    override suspend fun openProjectionWifiSettings(): Boolean = openCastWifiSettings()

    override fun castSettings(): Map<String, String> {
        val prefs = defaults.stringForKey(IOS_PROJECTION_PREFS) ?: return emptyMap()
        return runCatching {
            val obj = json.parseToJsonElement(prefs) as? JsonObject ?: return@runCatching emptyMap()
            obj.entries.mapNotNull { (key, value) ->
                (value as? JsonPrimitive)?.contentOrNull?.let { key to it }
            }.toMap()
        }.getOrDefault(emptyMap())
    }

    override fun saveCastSettings(options: Map<String, String>) {
        val merged = castSettings().toMutableMap().apply { putAll(options) }
        defaults.setObject(JsonObject(merged.mapValues { JsonPrimitive(it.value) }).toString(), forKey = IOS_PROJECTION_PREFS)
    }

    private suspend fun screenProject(identity: AppFeatureIdentity, action: String, args: JsonObject): Boolean {
        val delegate = screenCast ?: return false
        if (!repository.featureIdentityCurrent(identity)) return false
        val home = repository.state.value.responses["vehicle_home"]?.data as? JsonObject
        val source = if (args.containsKey("wifiAddress") || args.containsKey("wifiSsid") || args.containsKey("ssid")) args else (home ?: args)
        val network = parseCastNetwork(source)
        if (network != castNetwork) {
            castNetwork = network
            castWifiVerified = false
            castBroadcastProbed = false
        }
        val ok = when (action) {
            "status" -> true
            "request-permission", "start" -> {
                // iOS has no consent dialog: prepare the system broadcast picker, which the
                // page embeds so the user can tap it.
                val started = delegate.start()
                if (started) addCastLog("ReplayKit broadcast picker requested")
                started
            }
            "stop" -> {
                val stopped = delegate.stop()
                if (stopped) addCastLog("Screen broadcast stop requested")
                stopped
            }
            else -> false
        }
        val state = delegate.status()
        if (state == 3 && !castBroadcastProbed) {
            castBroadcastProbed = true
            castWifiVerified = probeCast(network, "original")
            addCastLog(if (castWifiVerified) "Broadcast is live; vehicle cast probe succeeded" else "Broadcast is live; vehicle cast probe did not answer")
        }
        if (state !in setOf(3, 4, 5)) castBroadcastProbed = false
        updateCastSnapshot(network, state)
        return ok
    }

    private suspend fun refreshCastStatus(args: JsonObject) {
        val delegate = screenCast ?: return
        val home = repository.state.value.responses["vehicle_home"]?.data as? JsonObject
        val source = if (args.containsKey("wifiAddress") || args.containsKey("wifiSsid") || args.containsKey("ssid")) args else home
        val network = if (source != null) parseCastNetwork(source) else castNetwork
        if (network != castNetwork && network.host.isNotBlank()) {
            castNetwork = network
            castWifiVerified = false
            castBroadcastProbed = false
        }
        val state = delegate.status()
        val nowMs = (NSDate().timeIntervalSince1970 * 1000.0).toLong()
        if (state == 3 && (!castWifiVerified && (!castBroadcastProbed || nowMs - castLastProbeAtMs >= 4_000L))) {
            castBroadcastProbed = true
            castLastProbeAtMs = nowMs
            castWifiVerified = probeCast(castNetwork, "original")
            addCastLog(if (castWifiVerified) "Broadcast is live; vehicle cast probe succeeded" else "Broadcast is live; vehicle cast probe did not answer")
        }
        if (state !in setOf(3, 4, 5)) {
            castBroadcastProbed = false
            castLastProbeAtMs = 0L
        }
        updateCastSnapshot(castNetwork, state)
    }

    private fun updateCastSnapshot(network: IosCastNetwork, state: Int = screenCast?.status() ?: 0) {
        val delegate = screenCast
        val phase = when (state) {
            2 -> "starting"
            3 -> "active"
            4 -> "paused"
            5 -> "stopping"
            6 -> "stopped"
            7 -> "failed"
            else -> "idle"
        }
        mutable.update { it.copy(cast = buildJsonObject {
            put("phase", phase)
            put("sessionActive", state in setOf(2, 3, 4, 5))
            put("previewReady", delegate?.hasPreviewFrame() == true)
            put("targetAvailable", delegate?.targetAvailable == true)
            put("wifiVerified", castWifiVerified)
            put("profileAvailable", delegate?.targetAvailable == true && network.profileReady)
            put("ssid", network.ssid)
            put("password", network.password)
            put("model", network.modelId)
            put("host", network.host)
            put("logs", buildJsonArray { castLogs.forEach { line -> add(line) } })
        }) }
    }

    private suspend fun carPlayProject(identity: AppFeatureIdentity, action: String, args: JsonObject): Boolean {
        val bridge = carPlay ?: return false
        return when (action) {
            "status" -> bridge.available
            "start" -> {
                if (!validCarPlayOptions(args)) return false
                bridge.start(args.stringValues())
            }
            "stop" -> bridge.stop()
            "test" -> {
                // iOS has no verified CarLife decoder or ReplayKit-to-CarLife encoder, so a
                // dynamic test pattern cannot be produced here.
                carWithinError = "IOS_PREVIEW_UNAVAILABLE"
                updateCarWithin()
                false
            }
            else -> false
        }
    }

    private fun validCarPlayOptions(args: JsonObject): Boolean {
        val values = args.stringValues()
        val width = values["width"]?.toIntOrNull() ?: return false
        val height = values["height"]?.toIntOrNull() ?: return false
        val channel = values["channel"]?.toIntOrNull() ?: return false
        val ssid = values["ssid"].orEmpty()
        val password = values["password"].orEmpty()
        return width in 320..3840 && height in 240..2160 && channel in 1..196 &&
            ssid.encodeToByteArray().size in 1..32 && '\u0000' !in ssid &&
            (password.isEmpty() || password.encodeToByteArray().size in 8..63 && '\u0000' !in password)
    }

    private fun JsonObject.stringValues(): Map<String, String> = entries.mapNotNull { (key, value) ->
        val primitive = value as? JsonPrimitive ?: return@mapNotNull null
        primitive.contentOrNull?.let { key to it }
    }.toMap()

    @Composable
    override fun CarLifePreview(identity: AppFeatureIdentity?, modifier: Modifier) {
        val delegate = screenCast
        if (delegate == null) {
            Box(modifier)
            return
        }
        UIKitView(modifier = modifier, factory = { delegate.previewView }, update = {})
    }

    override suspend fun wallpaper(
        identity: AppFeatureIdentity,
        action: String,
        spec: JsonObject,
        main: MediaAsset?,
        speed: MediaAsset?,
        manual: Boolean,
    ): Boolean {
        if (!repository.featureIdentityCurrent(identity)) return false
        val host = spec["host"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() } ?: "192.168.0.1"
        val port = spec["port"]?.jsonPrimitive?.intOrNull ?: IosMeterNetworkClient.DEFAULT_OTA_PORT
        return when (action) {
            "scan", "connect" -> {
                val endpoints = IosMeterNetworkClient.discoverMeters()
                mutable.update { snap ->
                    snap.copy(wallpaper = buildJsonObject {
                        put("connected", endpoints.isNotEmpty())
                        put("host", endpoints.firstOrNull()?.host ?: host)
                    })
                }
                endpoints.isNotEmpty()
            }
            "send", "upload" -> {
                val bytes = main?.bytes ?: speed?.bytes ?: return false
                val reply = IosMeterNetworkClient.sendBinary(host, port, "WALLPAPER " + bytes.size, bytes)
                reply.ok
            }
            else -> true
        }
    }

    override suspend fun copyText(value: String): Boolean {
        UIPasteboard.generalPasteboard.string = value
        return true
    }

    override suspend fun openArtworkFeedback(): Boolean {
        val url = NSURL.URLWithString("https://docs.qq.com/form/page/DSWZQQU9XcmxjbWZD") ?: return false
        UIApplication.sharedApplication.openURL(url, options = emptyMap<Any?, Any?>(), completionHandler = null)
        return true
    }

    @Composable
    override fun VehicleArtwork(
        identity: AppFeatureIdentity?,
        modifier: Modifier,
        onDoubleTap: (() -> Unit)?,
        fallback: @Composable (Modifier) -> Unit,
    ) {
        RenderIosArtwork(identity, modifier, paintColorOverride = null, paintFinishOverride = null, onDoubleTap = onDoubleTap, fallback = fallback)
    }

    @Composable
    override fun VehicleArtworkPreview(
        identity: AppFeatureIdentity?,
        modifier: Modifier,
        fallback: @Composable (Modifier) -> Unit,
    ) {
        RenderIosArtwork(identity, modifier, paintColorOverride = null, paintFinishOverride = null, fallback = fallback)
    }

    @Composable
    override fun VehicleArtworkPreview(
        identity: AppFeatureIdentity?,
        modifier: Modifier,
        paintColorOverride: String?,
        paintFinishOverride: String?,
        fallback: @Composable (Modifier) -> Unit,
    ) {
        RenderIosArtwork(identity, modifier, paintColorOverride, paintFinishOverride, fallback = fallback)
    }

    @Composable
    private fun RenderIosArtwork(
        identity: AppFeatureIdentity?,
        modifier: Modifier,
        paintColorOverride: String?,
        paintFinishOverride: String?,
        onDoubleTap: (() -> Unit)? = null,
        fallback: @Composable (Modifier) -> Unit,
    ) {
        val appState by repository.state.collectAsState()
        val appearance by snapshot.collectAsState()
        LaunchedEffect(identity) { loadAppearance(identity) }

        val home = (appState.responses["vehicle_home"]?.data as? JsonObject)?.takeIf {
            val vin = it.text("vinNo").ifBlank { it.text("vin") }
            vin == identity?.vin
        } ?: appState.vehicle?.raw ?: JsonObject(emptyMap())

        val officialPic = listOf(
            home.text("vehicleScalePicUrl"),
            home.text("scalePic"),
            home.text("vehiclePicUrl"),
        ).firstOrNull { it.startsWith("https://") }.orEmpty()
        val official3d = home.text("vehiclePic3dUrl").trim().takeIf { it.startsWith("https://") }.orEmpty()

        val art = appearance.artwork
        val localArtUrl = if (art.source == "custom" || art.source == "preset") {
            identity?.vin?.let { vin ->
                localAssetUrl(normVin(vin), art.channel3d)
                    ?.takeIf { url -> url.path?.let { NSFileManager.defaultManager.fileExistsAtPath(it) } == true }
                    ?.path
            }
        } else null
        val active3dUrl = when {
            !art.channel3d -> ""
            art.source == "preset" && art.url.startsWith("https://") -> art.url
            art.source == "default" || art.source.isBlank() -> official3d
            else -> ""
        }
        val activePicUrl = when {
            art.source == "preset" && !art.channel3d && art.url.startsWith("https://") -> art.url
            else -> officialPic
        }
        val effectivePaintColor = paintColorOverride ?: art.paintColor
        val effectivePaintFinish = (paintFinishOverride ?: art.paintFinish).ifBlank { "gloss" }
        val artIdentity = listOf(identity, art.channel3d, art.source, active3dUrl, activePicUrl, localArtUrl, appearance.artworkRevision, effectivePaintColor, effectivePaintFinish)
        val modelKey = listOf(identity?.vin.orEmpty(), art.channel3d, art.source, active3dUrl, localArtUrl, appearance.artworkRevision)
        val currentDoubleTap by rememberUpdatedState(onDoubleTap)
        val doubleTap = doubleTap@{
            if (currentDoubleTap != null &&
                (identity == null || repository.featureIdentityCurrent(identity))) currentDoubleTap?.invoke()
        }

        // 2D 车图同时作为 2D 模式主画面、3D 加载期间的垫底画面与 3D 失败时的自动兜底画面，避免出现一片空白
        val localPicPath = if (localArtUrl != null && !art.channel3d) localArtUrl else null
        val picKey = listOf(localPicPath, activePicUrl, appearance.artworkRevision)
        var bitmap by remember(picKey) { mutableStateOf<ImageBitmap?>(null) }
        LaunchedEffect(picKey) {
            if (localPicPath == null && activePicUrl.isBlank()) {
                bitmap = null
                return@LaunchedEffect
            }
            bitmap = withContext(Dispatchers.Default) {
                runCatching {
                    val bytes = if (localPicPath != null) {
                        iosReadBounded(NSURL.fileURLWithPath(localPicPath, isDirectory = false), IMAGE_PICK_LIMIT)
                    } else {
                        client.get(activePicUrl).readRawBytes().takeIf { it.size <= IMAGE_PICK_LIMIT }
                    }
                    bytes?.let { decodeImage(it) }
                }.getOrNull()
            }
        }

        @Composable
        fun Render2dOrFallback(boxModifier: Modifier) {
            val bmp = bitmap
            if (bmp != null) {
                Box(
                    boxModifier.then(Modifier.pointerInput(artIdentity) { detectTapGestures(onDoubleTap = { doubleTap() }) }),
                    contentAlignment = Alignment.Center,
                ) {
                    Image(
                        bitmap = bmp,
                        contentDescription = art.name.ifBlank { appState.vehicle?.name },
                        contentScale = ContentScale.Fit,
                        modifier = Modifier.fillMaxSize().padding(8.dp),
                    )
                }
            } else {
                fallback(boxModifier)
            }
        }

        val wants3d = art.channel3d && IosModelViewerBridge.available && (localArtUrl != null || active3dUrl.isNotBlank())
        if (wants3d) {
            var stagedRootPath by remember(modelKey) { mutableStateOf<String?>(null) }
            var stagedModelRelPath by remember(modelKey) { mutableStateOf<String?>(null) }
            var modelReady by remember(modelKey) { mutableStateOf(false) }
            var modelFailed by remember(modelKey) { mutableStateOf(false) }
            var retryAttempt by remember(modelKey) { mutableIntStateOf(0) }

            LaunchedEffect(modelKey, retryAttempt) {
                modelReady = false
                modelFailed = false
                val prepared = withContext(Dispatchers.Default) {
                    prepareIosOfflineModelViewer(
                        localModelPath = localArtUrl,
                        remoteModelUrl = active3dUrl,
                        vin = identity?.vin.orEmpty(),
                        revision = appearance.artworkRevision,
                    )
                }
                if (prepared.rootPath != null && prepared.modelRelPath != null) {
                    stagedRootPath = prepared.rootPath
                    stagedModelRelPath = prepared.modelRelPath
                } else {
                    IosAppLog.event(
                        "vehicle-3d",
                        "3D 车模准备失败",
                        "attempt=${retryAttempt + 1} reason=${prepared.error} url=${active3dUrl.take(80)} local=${localArtUrl != null}",
                        failed = true,
                    )
                    // 首次遇到网络抖动或冷启动未就绪时自动静默重试一次，避免永久回退 2D
                    if (retryAttempt == 0 && localArtUrl == null && active3dUrl.startsWith("https://")) {
                        delay(2_500L)
                        retryAttempt = 1
                    } else {
                        modelFailed = true
                    }
                }
            }

            val rootPath = stagedRootPath
            val relPath = stagedModelRelPath
            if (rootPath != null && relPath != null && !modelFailed) {
                Box(modifier) {
                    if (!modelReady) {
                        Render2dOrFallback(Modifier.fillMaxSize())
                    }
                    // 不对 UIKitView 施加 alpha(0f)：iOS WebKit 在完全透明视图上可能挂起 WebGL 与 rAF 渲染，
                    // WKWebView 自身背景已设为透明，加载期间自然透出底层 2D 车图，就绪后无缝切换为 3D。
                    IosModelViewer3D(
                        rootDirPath = rootPath,
                        modelRelPath = relPath,
                        paintColor = effectivePaintColor,
                        paintFinish = effectivePaintFinish,
                        onReady = {
                            modelReady = true
                            IosAppLog.event("vehicle-3d", "3D 车模就绪", "src=$relPath")
                        },
                        onFailed = { reason ->
                            modelFailed = true
                            // 若远程缓存文件疑似损坏，自动清理以便下次重新下载
                            if (relPath.startsWith("models/remote_")) {
                                val cachedUrl = NSURL.fileURLWithPath(rootPath, isDirectory = true)
                                    .URLByAppendingPathComponent(relPath, isDirectory = false)
                                cachedUrl?.let(::iosRemoveBestEffort)
                            }
                            IosAppLog.event("vehicle-3d", "3D 车模渲染失败", "$reason src=$relPath", failed = true)
                        },
                        modifier = Modifier.fillMaxSize(),
                    )
                }
                return
            }
        }

        Render2dOrFallback(modifier)
    }
}

private const val IOS_MODEL_VIEWER_MAIN_ASSET = "vehicle-viewer/model-viewer-umd.min.js"

private val IOS_MODEL_VIEWER_OPTIONAL_ASSETS = listOf(
    "vehicle-viewer/draco/1.5.6/draco_decoder.js",
    "vehicle-viewer/draco/1.5.6/draco_decoder.wasm",
    "vehicle-viewer/draco/1.5.6/draco_wasm_wrapper.js",
    "vehicle-viewer/basis/2021-04-15-ba1c3e4/basis_transcoder.js",
    "vehicle-viewer/basis/2021-04-15-ba1c3e4/basis_transcoder.wasm",
    "vehicle-viewer/meshopt/0.18.1/meshopt_decoder.js",
)

private data class IosModelViewerStageResult(
    val rootPath: String? = null,
    val modelRelPath: String? = null,
    val error: String = "",
)

private suspend fun iosReadBundledViewerAsset(rel: String): Pair<ByteArray?, String> {
    var primaryErr = ""
    val fromRes = runCatching { Res.readBytes("files/$rel") }
        .onFailure { primaryErr = it::class.simpleName.orEmpty() + ":" + it.message.orEmpty().take(80) }
        .getOrNull()
    if (fromRes != null && fromRes.isNotEmpty()) return fromRes to ""

    // 兜底直接从 .app 包内 compose-resources 目录查找（兼容不同资源包名目录结构）
    val fm = NSFileManager.defaultManager
    val bundleRoot = NSBundle.mainBundle.resourceURL
    if (bundleRoot != null) {
        val candidates = mutableListOf<String>()
        candidates += "compose-resources/composeResources/io.github.lswlc33.zeehocoui.resources/files/$rel"
        candidates += "compose-resources/composeResources/zeehocoui.composeapp.generated.resources/files/$rel"
        candidates += "compose-resources/files/$rel"
        val resRootUrl = bundleRoot.URLByAppendingPathComponent("compose-resources/composeResources", isDirectory = true)
        val resRootPath = resRootUrl?.path
        if (resRootPath != null) {
            val entries = fm.contentsOfDirectoryAtPath(resRootPath, error = null)
            entries?.forEach { entry ->
                val name = entry as? String ?: return@forEach
                candidates += "compose-resources/composeResources/$name/files/$rel"
            }
        }
        for (candidate in candidates.distinct()) {
            val url = bundleRoot.URLByAppendingPathComponent(candidate, isDirectory = false) ?: continue
            val path = url.path ?: continue
            if (fm.fileExistsAtPath(path)) {
                val bytes = runCatching { iosReadBounded(url, 8 * 1024 * 1024) }.getOrNull()
                if (bytes != null && bytes.isNotEmpty()) return bytes to ""
            }
        }
    }
    return null to "res($primaryErr)+bundle_missing($rel)"
}

private fun iosModelViewerCacheDir(): NSURL? {
    val base = NSFileManager.defaultManager.URLsForDirectory(
        NSCachesDirectory,
        inDomains = NSUserDomainMask,
    ).firstOrNull() as? NSURL ?: return null
    val dir = base.URLByAppendingPathComponent("coui-model-viewer-v2", isDirectory = true) ?: return null
    NSFileManager.defaultManager.createDirectoryAtURL(dir, withIntermediateDirectories = true, attributes = null, error = null)
    return dir
}

private fun iosSafeModelHash(value: String): String {
    var h1 = 0x811c9dc5u
    var h2 = 0x9e3779b9u
    for (ch in value) {
        h1 = (h1 xor ch.code.toUInt()) * 0x01000193u
        h2 = ((h2 shl 5) + h2) xor ch.code.toUInt()
    }
    return h1.toString(16).padStart(8, '0') + h2.toString(16).padStart(8, '0')
}

private fun iosValidGlbOrGltf(bytes: ByteArray): Boolean {
    if (bytes.size < 16) return false
    // 二进制 GLB 魔数 "glTF"
    if (bytes[0] == 0x67.toByte() && bytes[1] == 0x6C.toByte() &&
        bytes[2] == 0x54.toByte() && bytes[3] == 0x46.toByte()) return true
    // 文本 GLTF JSON 兜底校验
    var idx = 0
    while (idx < bytes.size && idx < 32 && bytes[idx].toInt().toChar().isWhitespace()) idx++
    return idx < bytes.size && bytes[idx] == '{'.code.toByte()
}

private fun iosRemoteModelMirrors(primaryUrl: String): List<String> {
    val list = linkedSetOf(primaryUrl)
    val marker = "/models/pic3d/"
    val idx = primaryUrl.indexOf(marker)
    if (idx >= 0 && ("zeeho-3d-models" in primaryUrl)) {
        val tail = primaryUrl.substring(idx + 1) // "models/pic3d/..."
        list += "https://cdn.jsdelivr.net/gh/lswlc33/zeeho-3d-models@main/$tail"
        list += "https://lswlc33.github.io/zeeho-3d-models/$tail"
        list += "https://raw.githubusercontent.com/lswlc33/zeeho-3d-models/main/$tail"
    }
    return list.toList()
}

/**
 * 1) 将打包在 composeResources/files/vehicle-viewer/ 下的离线 UMD 引擎与可选 Draco/Basis/Meshopt 解码器释放到缓存目录；
 * 2) 将本地已保存的 .glb（custom/preset）或使用独立长超时（120s、允许重定向）客户端下载的官方/仓库 .glb 落盘至同一沙盒目录；
 * 返回 [IosModelViewerStageResult]，任一步失败均给出精确诊断原因，不再静默失败。
 */
private suspend fun prepareIosOfflineModelViewer(
    localModelPath: String?,
    remoteModelUrl: String,
    vin: String,
    revision: Long,
): IosModelViewerStageResult {
    val fm = NSFileManager.defaultManager
    val rootUrl = iosModelViewerCacheDir() ?: return IosModelViewerStageResult(error = "cache_dir_unavailable")
    val rootPath = rootUrl.path ?: return IosModelViewerStageResult(error = "cache_path_null")

    suspend fun ensureAsset(rel: String, required: Boolean): String? {
        val target = rootUrl.URLByAppendingPathComponent(rel, isDirectory = false)
            ?: return if (required) "asset_url_failed($rel)" else null
        val targetPath = target.path
            ?: return if (required) "asset_path_failed($rel)" else null
        if (fm.fileExistsAtPath(targetPath)) return null
        val (bytes, err) = iosReadBundledViewerAsset(rel)
        if (bytes == null) return if (required) "asset_read_failed($err)" else null
        val parentRel = rel.substringBeforeLast('/', "")
        if (parentRel.isNotEmpty()) {
            val parent = rootUrl.URLByAppendingPathComponent(parentRel, isDirectory = true)
                ?: return if (required) "asset_parent_failed($rel)" else null
            fm.createDirectoryAtURL(parent, withIntermediateDirectories = true, attributes = null, error = null)
        }
        val written = bytes.iosData().writeToURL(target, options = NSDataWritingAtomic, error = null)
        return if (!written && required) "asset_write_failed($rel)" else null
    }

    // 1. 先释放必需的离线 model-viewer 主脚本；再尽力释放可选解码器（官方 AE3 Pro 为标准 glTF 2.0，无需 Draco/Basis 也可直接渲染）
    ensureAsset(IOS_MODEL_VIEWER_MAIN_ASSET, required = true)?.let {
        return IosModelViewerStageResult(error = it)
    }
    for (rel in IOS_MODEL_VIEWER_OPTIONAL_ASSETS) {
        ensureAsset(rel, required = false)
    }

    // 2. 准备 models/ 目录并落盘当前 .glb
    val modelsDir = rootUrl.URLByAppendingPathComponent("models", isDirectory = true)
        ?: return IosModelViewerStageResult(error = "models_dir_failed")
    fm.createDirectoryAtURL(modelsDir, withIntermediateDirectories = true, attributes = null, error = null)

    if (!localModelPath.isNullOrBlank() && fm.fileExistsAtPath(localModelPath)) {
        val rel = "models/local_${iosSafeModelHash(vin + ":" + revision + ":" + localModelPath)}.glb"
        val target = rootUrl.URLByAppendingPathComponent(rel, isDirectory = false)
            ?: return IosModelViewerStageResult(error = "local_target_url_failed")
        val targetPath = target.path ?: return IosModelViewerStageResult(error = "local_target_path_failed")
        if (!fm.fileExistsAtPath(targetPath)) {
            val bytes = runCatching {
                iosReadBounded(NSURL.fileURLWithPath(localModelPath, isDirectory = false), 24 * 1024 * 1024)
            }.getOrNull() ?: return IosModelViewerStageResult(error = "local_read_failed")
            if (!iosValidGlbOrGltf(bytes)) return IosModelViewerStageResult(error = "local_invalid_glb(${bytes.size}B)")
            if (!bytes.iosData().writeToURL(target, options = NSDataWritingAtomic, error = null)) {
                return IosModelViewerStageResult(error = "local_write_failed")
            }
        }
        return IosModelViewerStageResult(rootPath = rootPath, modelRelPath = rel)
    }

    if (remoteModelUrl.startsWith("https://")) {
        val rel = "models/remote_${iosSafeModelHash(remoteModelUrl)}.glb"
        val target = rootUrl.URLByAppendingPathComponent(rel, isDirectory = false)
            ?: return IosModelViewerStageResult(error = "remote_target_url_failed")
        val targetPath = target.path ?: return IosModelViewerStageResult(error = "remote_target_path_failed")
        if (fm.fileExistsAtPath(targetPath)) {
            val existingHead = runCatching { iosReadBounded(target, 24 * 1024 * 1024) }.getOrNull()
            if (existingHead != null && iosValidGlbOrGltf(existingHead)) {
                return IosModelViewerStageResult(rootPath = rootPath, modelRelPath = rel)
            }
            iosRemoveBestEffort(target)
        }
        val errors = mutableListOf<String>()
        val downloadClient = createIosModelDownloadClient(resourceSeconds = 120)
        try {
            for (candidate in iosRemoteModelMirrors(remoteModelUrl)) {
                val reply = runCatching { downloadClient.get(candidate) }
                val response = reply.getOrElse { ex ->
                    errors += "get(${ex::class.simpleName}:${ex.message.orEmpty().take(50)})"
                    continue
                }
                val status = response.status.value
                if (status !in 200..299) {
                    errors += "http_$status"
                    continue
                }
                val downloaded = runCatching { response.readRawBytes() }.getOrElse { ex ->
                    errors += "read(${ex::class.simpleName}:${ex.message.orEmpty().take(50)})"
                    continue
                }
                if (downloaded.size > 24 * 1024 * 1024) {
                    errors += "too_large(${downloaded.size}B)"
                    continue
                }
                if (!iosValidGlbOrGltf(downloaded)) {
                    errors += "invalid_glb(${downloaded.size}B)"
                    continue
                }
                if (downloaded.iosData().writeToURL(target, options = NSDataWritingAtomic, error = null)) {
                    return IosModelViewerStageResult(rootPath = rootPath, modelRelPath = rel)
                }
                errors += "write_failed(${downloaded.size}B)"
            }
        } finally {
            downloadClient.close()
        }
        return IosModelViewerStageResult(error = "download_failed[${errors.joinToString(";").take(140)}]")
    }
    return IosModelViewerStageResult(error = "no_valid_model_source")
}

@Composable
private fun IosModelViewer3D(
    rootDirPath: String,
    modelRelPath: String,
    paintColor: String,
    paintFinish: String,
    onReady: () -> Unit,
    onFailed: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val latestOnReady by rememberUpdatedState(onReady)
    val latestOnFailed by rememberUpdatedState(onFailed)
    val schemeOrigin = "${IosModelViewerBridge.SCHEME}://local"
    val modelSrc = "$schemeOrigin/$modelRelPath"
    val loadedSrc = remember { mutableStateOf("") }
    val webViewHolder = remember { mutableStateOf<WKWebView?>(null) }

    fun writeViewerPage(initialSrc: String, color: String, finish: String): Boolean {
        val pageUrl = NSURL.fileURLWithPath(rootDirPath, isDirectory = true)
            .URLByAppendingPathComponent("viewer.html", isDirectory = false) ?: return false
        val html = iosOfflineModelViewerHtml(schemeOrigin, initialSrc, color, finish)
        return html.encodeToByteArray().iosData().writeToURL(pageUrl, options = NSDataWritingAtomic, error = null)
    }

    DisposableEffect(Unit) {
        onDispose {
            webViewHolder.value?.configuration?.userContentController
                ?.removeScriptMessageHandlerForName(IosModelViewerBridge.MESSAGE_NAME)
            webViewHolder.value = null
        }
    }

    UIKitView(
        modifier = modifier,
        factory = {
            val cfg = WKWebViewConfiguration().apply {
                allowsInlineMediaPlayback = true
            }
            val sink = object : IosModelViewerStatusSink {
                override fun onStatus(status: String) {
                    when {
                        status == "ready" -> latestOnReady()
                        status.startsWith("error:") || status in setOf("renderer", "noscript", "notupgraded", "nowebgl") ->
                            latestOnFailed(status)
                    }
                }
            }
            IosModelViewerBridge.apply(cfg, rootDirPath, sink)
            WKWebView(frame = platform.CoreGraphics.CGRectMake(0.0, 0.0, 320.0, 240.0), configuration = cfg).apply {
                webViewHolder.value = this
                autoresizingMask = UIViewAutoresizingFlexibleWidth or UIViewAutoresizingFlexibleHeight
                opaque = false
                backgroundColor = UIColor.clearColor
                scrollView.scrollEnabled = false
                scrollView.bounces = false
                scrollView.backgroundColor = UIColor.clearColor
                loadedSrc.value = modelSrc
                if (writeViewerPage(modelSrc, paintColor, paintFinish)) {
                    NSURL.URLWithString("$schemeOrigin/viewer.html?v=${iosSafeModelHash(modelSrc)}")?.let { url ->
                        loadRequest(NSURLRequest.requestWithURL(url))
                    }
                } else {
                    latestOnFailed("error:write_html")
                }
            }
        },
        update = { webView ->
            val c = iosJsEscape(paintColor)
            val f = iosJsEscape(paintFinish.ifBlank { "gloss" })
            if (loadedSrc.value != modelSrc) {
                loadedSrc.value = modelSrc
                val s = iosJsEscape(modelSrc)
                webView.evaluateJavaScript(
                    "if (window.__zeehoLoadModel) { window.__zeehoLoadModel('$s','$c','$f'); }",
                    completionHandler = null,
                )
            } else {
                webView.evaluateJavaScript(
                    "if (window.__zeehoApplyPaint) { window.__zeehoApplyPaint('$c','$f'); }",
                    completionHandler = null,
                )
            }
        },
    )
}

private fun iosJsEscape(value: String): String = buildString(value.length + 8) {
    for (ch in value) {
        when (ch) {
            '\\' -> append("\\\\")
            '"' -> append("\\\"")
            '\'' -> append("\\'")
            '<' -> append("\\u003c")
            '>' -> append("\\u003e")
            '&' -> append("\\u0026")
            '\n', '\r' -> Unit
            else -> append(ch)
        }
    }
}

private fun iosOfflineModelViewerHtml(
    schemeOrigin: String,
    rawUrl: String,
    paintColor: String,
    paintFinish: String,
): String {
    val origin = iosJsEscape(schemeOrigin)
    val src = iosJsEscape(rawUrl)
    val initColor = iosJsEscape(paintColor)
    val initFinish = iosJsEscape(paintFinish.ifBlank { "gloss" })
    val msgName = IosModelViewerBridge.MESSAGE_NAME
    return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <style>
          :root{color-scheme:light dark}
          html,body{margin:0;padding:0;width:100%;height:100%;background:transparent;overflow:hidden}
          model-viewer{position:fixed;inset:0;width:100%;height:100%;display:block;background:transparent;--progress-bar-color:transparent}
        </style>
        </head><body>
        <script>
          (function(){
            var report = function(value){
              try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.$msgName) {
                  window.webkit.messageHandlers.$msgName.postMessage(String(value));
                }
              } catch(e) {}
            };
            var settled = false, booted = false;
            var finish = function(value){ if (settled) return; settled = true; report(value); };
            window.addEventListener('error', function(e){
              if (!settled && e && e.message) finish('error:js:' + String(e.message).slice(0, 80));
            });
            setTimeout(function(){ finish('error:timeout'); }, 35000);
            window.__zeehoRendererFailed = function(){ finish('renderer'); };
            window.__zeehoBoot = function(){
              if (booted || settled) return;
              booted = true;
              try {
                var Viewer = window.customElements && window.customElements.get('model-viewer');
                if (!Viewer) { finish('noscript'); return; }
                // 全部指向同源离线目录，零外网 CDN 依赖，零 CORS 拦截
                Viewer.dracoDecoderLocation = '$origin/vehicle-viewer/draco/1.5.6/';
                Viewer.ktx2TranscoderLocation = '$origin/vehicle-viewer/basis/2021-04-15-ba1c3e4/';
                Viewer.meshoptDecoderLocation = '$origin/vehicle-viewer/meshopt/0.18.1/meshopt_decoder.js';
                var probe = document.createElement('canvas');
                if (!window.WebGLRenderingContext || !(probe.getContext('webgl2') || probe.getContext('webgl') || probe.getContext('experimental-webgl'))) {
                  finish('nowebgl'); return;
                }
                var mv = document.createElement('model-viewer');
                mv.id = 'mv';
                var attrs = {
                  alt: '', 'camera-controls': '', 'touch-action': 'none', 'interaction-prompt': 'none',
                  'shadow-intensity': '0', exposure: '1', 'camera-orbit': '0deg 90deg 2.6m',
                  'camera-target': '0m auto auto', 'min-camera-orbit': '-90deg 0deg auto',
                  'max-camera-orbit': '90deg 180deg auto', 'interpolation-decay': '200',
                  'disable-tap': '', 'disable-zoom': '', 'disable-pan': '', loading: 'eager', reveal: 'auto'
                };
                Object.keys(attrs).forEach(function(k){ mv.setAttribute(k, attrs[k]); });
                var notifyResize = function(){ try { window.dispatchEvent(new Event('resize')); } catch(e){} };
                if (window.ResizeObserver) {
                  try { new ResizeObserver(notifyResize).observe(document.documentElement); } catch(e){}
                }
                setTimeout(notifyResize, 180);

                var pending = { color: '$initColor', finish: '$initFinish' };
                var orig = null;
                function parseHex(h){
                  var s = (h || '').trim().replace(/^#/, '');
                  if (!/^[0-9a-fA-F]{6}$/.test(s)) return null;
                  function lin(c){ var v = c / 255; return v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }
                  return [lin(parseInt(s.slice(0,2),16)), lin(parseInt(s.slice(2,4),16)), lin(parseInt(s.slice(4,6),16)), 1];
                }
                function isBody(m, base){
                  var n = ((m && m.name) || '').toLowerCase();
                  if (/tire|tyre|wheel|rim|glass|window|lamp|light|led|chrome|seat|saddle|rubber|brake|disc|screen|dash|meter|logo|badge|bolt|screw|spring|shock|mirror|chain|belt|cable|hose|wire|stand|pedal|grip|handle|black|dark|carbon/.test(n)) return false;
                  if (/body|paint|shell|fairing|carpaint|panel|cover|fender|hood|tank|side|front|rear|main|color|coat/.test(n)) return true;
                  if (m.alphaMode === 'BLEND' || (base && base[3] < 0.95)) return false;
                  if (base && base[0] < 0.04 && base[1] < 0.04 && base[2] < 0.04) return false;
                  return true;
                }
                window.__zeehoApplyPaint = function(hex, fin){
                  pending = { color: hex || '', finish: fin || 'gloss' };
                  try {
                    if (!mv || !mv.model || !mv.model.materials) return;
                    var mats = mv.model.materials;
                    if (!orig) {
                      orig = mats.map(function(m){
                        var p = m.pbrMetallicRoughness;
                        return { base: p && p.baseColorFactor ? p.baseColorFactor.slice() : [1,1,1,1], met: p ? p.metallicFactor : 0, rough: p ? p.roughnessFactor : 0.5, body: isBody(m, p && p.baseColorFactor) };
                      });
                    }
                    var rgba = parseHex(pending.color);
                    var met = pending.finish === 'metallic' ? 0.72 : (pending.finish === 'matte' ? 0.12 : 0.28);
                    var rough = pending.finish === 'matte' ? 0.68 : (pending.finish === 'metallic' ? 0.24 : 0.18);
                    for (var i = 0; i < mats.length; i++) {
                      var o = orig[i], p = mats[i].pbrMetallicRoughness;
                      if (!p || !o.body) continue;
                      if (!rgba) { p.setBaseColorFactor(o.base); p.setMetallicFactor(o.met); p.setRoughnessFactor(o.rough); }
                      else { p.setBaseColorFactor(rgba); p.setMetallicFactor(met); p.setRoughnessFactor(rough); }
                    }
                  } catch(e){}
                };
                window.__zeehoLoadModel = function(nextUrl, hex, fin){
                  if (!nextUrl) return false;
                  settled = false;
                  orig = null;
                  pending = { color: hex || '', finish: fin || 'gloss' };
                  mv.setAttribute('src', nextUrl);
                  return true;
                };
                mv.addEventListener('load', function(){
                  notifyResize();
                  if (pending.color) window.__zeehoApplyPaint(pending.color, pending.finish);
                  finish('ready');
                });
                mv.addEventListener('error', function(ev){
                  var detail = (ev && ev.detail) || {};
                  finish('error:' + (detail.type || mv.error || 'load'));
                });
                mv.setAttribute('src', '$src');
                document.body.appendChild(mv);
                if (!(mv instanceof Viewer)) finish('notupgraded');
              } catch(e) {
                finish('renderer');
              }
            };
          })();
        </script>
        <script src="$origin/vehicle-viewer/model-viewer-umd.min.js" onload="window.__zeehoBoot()" onerror="window.__zeehoRendererFailed()"></script>
        </body></html>
    """.trimIndent()
}
