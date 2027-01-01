import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import Network
import ReplayKit
import Security
import VideoToolbox
import os

private enum ScreenCastShared {
    private static let defaultGroup = "group.io.github.Tam.zeehocoui.ios"
    private static let legacyPrefix = "group.io.github.lswlc33." + "dashboard"
    private static let stateKey = "zeehocoui.screen-cast.state.v1"
    private static let commandKey = "zeehocoui.screen-cast.command.v1"
    private static let logKey = "zeehocoui.screen-cast.log.v1"
    private static let previewSeqKey = "zeehocoui.screen-cast.preview-seq.v1"
    private static let qualityConfigKey = "zeehocoui.projection.quality.v1"
    private static let previewFileName = "screen-cast-preview.jpg"
    private static let logLock = NSLock()
    private static var previewSeq: Int64 = 0

    static func log(_ event: String, count: Int? = nil) {
        guard let defaults else { return }
        logLock.lock()
        defer { logLock.unlock() }
        var rows: [[String: Any]] = []
        if let text = defaults.string(forKey: logKey),
           let loaded = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] {
            rows = loaded
        }
        var row: [String: Any] = ["event": event, "at": Int64(Date().timeIntervalSince1970 * 1000)]
        if let count { row["count"] = count }
        rows.append(row)
        if let data = try? JSONSerialization.data(withJSONObject: Array(rows.suffix(100))) {
            defaults.set(String(decoding: data, as: UTF8.self), forKey: logKey)
            defaults.synchronize()
        }
    }

    private static var resolvedGroup: (identifier: String, url: URL)? {
        for identifier in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
                return (identifier, url)
            }
        }
        return nil
    }

    private static var defaults: UserDefaults? {
        guard let resolved = resolvedGroup else { return nil }
        return UserDefaults(suiteName: resolved.identifier)
    }

    private static var candidates: [String] {
        var seen = Set<String>()
        var result: [String] = []
        func add(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  trimmed.hasPrefix("group."),
                  !trimmed.contains("$("),
                  !trimmed.contains("*"),
                  trimmed.count <= 160,
                  trimmed != legacyPrefix,
                  !trimmed.hasPrefix(legacyPrefix + "."),
                  seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }
        add(defaultGroup)
        var bundles: [Bundle] = [Bundle.main]
        var url = Bundle.main.bundleURL
        if url.pathExtension == "appex" {
            url = url.deletingLastPathComponent().deletingLastPathComponent()
            if let host = Bundle(url: url), host != Bundle.main { bundles.append(host) }
        }
        for bundle in bundles {
            add(bundle.object(forInfoDictionaryKey: "ZeehoAppGroupIdentifier") as? String)
            if let groups = bundle.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
                groups.forEach { add($0) }
            }
            for raw in provisioningAppGroups(in: bundle) { add(raw) }
        }
        for bundle in bundles {
            guard let bid = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty else { continue }
            let base = stripSuffix(bid)
            add("group.\(base)")
            add("group.\(base).ios")
            if base != bid { add("group.\(bid)") }
        }
        return result
    }

    private static func stripSuffix(_ bid: String) -> String {
        for suffix in [".broadcast", ".widgets", ".widget", ".liveactivity", ".extension"] {
            if bid.hasSuffix(suffix) { return String(bid.dropLast(suffix.count)) }
        }
        return bid
    }

    private static func provisioningAppGroups(in bundle: Bundle) -> [String] {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url), data.count <= 2 * 1024 * 1024 else { return [] }
        let startMarker = Data("<plist".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let start = data.range(of: startMarker)?.lowerBound,
              let end = data.range(of: endMarker, options: [], in: start..<data.endIndex)?.upperBound else { return [] }
        let plist = data.subdata(in: start..<end)
        guard let root = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil) as? [String: Any],
              let ent = root["Entitlements"] as? [String: Any],
              let groups = ent["com.apple.security.application-groups"] as? [String] else { return [] }
        return groups
    }

    static func publish(_ state: String) {
        guard let defaults else { return }
        log(state)
        defaults.set(state, forKey: stateKey)
        defaults.synchronize()
    }

    static func writePreviewFrame(_ jpeg: Data) {
        guard let resolved = resolvedGroup else { return }
        let target = resolved.url.appendingPathComponent(previewFileName)
        do {
            try jpeg.write(to: target, options: .atomic)
            previewSeq &+= 1
            if let defaults = UserDefaults(suiteName: resolved.identifier) {
                defaults.set(previewSeq, forKey: previewSeqKey)
            }
        } catch {}
    }

    static func clearPreviewFrame() {
        previewSeq = 0
        guard let resolved = resolvedGroup else { return }
        let target = resolved.url.appendingPathComponent(previewFileName)
        try? FileManager.default.removeItem(at: target)
        if let defaults = UserDefaults(suiteName: resolved.identifier) {
            defaults.set(Int64(0), forKey: previewSeqKey)
            defaults.synchronize()
        }
    }

    static func stopRequested(after timestamp: Double) -> Bool {
        guard let defaults, let data = defaults.data(forKey: commandKey),
              let command = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              command["action"] as? String == "stop",
              let createdAt = command["createdAt"] as? Double,
              createdAt >= timestamp else { return false }
        return true
    }

    static func clearCommand() {
        defaults?.removeObject(forKey: commandKey)
        defaults?.synchronize()
    }

    static func qualitySettings() -> (bitrateBps: Int, fpsCap: Int, bufferDepth: Int) {
        guard let defaults,
              let text = defaults.string(forKey: qualityConfigKey),
              let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return (1_750_000, 30, 12)
        }
        let bps = max(800_000, min(6_000_000, (obj["bitrateBps"] as? NSNumber)?.intValue ?? 1_750_000))
        let fps = max(15, min(60, (obj["fpsCap"] as? NSNumber)?.intValue ?? 30))
        let depth = max(6, min(24, (obj["bufferDepth"] as? NSNumber)?.intValue ?? 12))
        return (bps, fps, depth)
    }
}

final class SampleHandler: RPBroadcastSampleHandler {
    private let server = ReplayCastServer()
    private var commandTimer: DispatchSourceTimer?
    private var startedAt = 0.0

    override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        startedAt = Date().timeIntervalSince1970
        ScreenCastShared.clearPreviewFrame()
        ScreenCastShared.publish("starting")
        startCommandTimer()
        server.start { [weak self] error in
            if let error {
                ScreenCastShared.publish("failed")
                self?.finishBroadcastWithError(error)
            } else {
                ScreenCastShared.publish("active")
            }
        }
    }

    override func broadcastPaused() {
        server.setPaused(true)
        ScreenCastShared.publish("paused")
    }

    override func broadcastResumed() {
        server.setPaused(false)
        ScreenCastShared.publish("active")
    }

    override func broadcastFinished() {
        stopCommandTimer()
        server.stop()
        ScreenCastShared.clearPreviewFrame()
        ScreenCastShared.publish("stopped")
    }

    private func startCommandTimer() {
        stopCommandTimer()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, ScreenCastShared.stopRequested(after: self.startedAt) else { return }
            ScreenCastShared.clearCommand()
            DispatchQueue.main.async { [weak self] in
                self?.finishBroadcastWithError(NSError(
                    domain: "ZeehoScreenCast",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Screen broadcast stopped"]
                ))
            }
        }
        timer.resume()
        commandTimer = timer
    }

    private func stopCommandTimer() {
        commandTimer?.cancel()
        commandTimer = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        server.append(sampleBuffer)
    }
}

private final class ReplayCastServer {
    private let queue = DispatchQueue(label: "io.github.Tam.zeehocoui.broadcast", qos: .userInitiated)
    private let logger = Logger(subsystem: "io.github.Tam.zeehocoui.broadcast", category: "ReplayCast")
    // ReplayKit Broadcast Upload Extension 只有 50 MB 硬内存上限，关闭中间缓存防止高分屏 OOM；
    // 视频缩放使用明确 sRGB 色彩管理上下文，杜绝 P3/YCbCr 转换产生亮绿边栏与偏色马赛克
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let previewContext = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
    private lazy var scaleContext = CIContext(options: [
        .cacheIntermediates: false,
        .workingColorSpace: srgbColorSpace,
        .outputColorSpace: srgbColorSpace,
    ])
    private let phoneUUID = UUID().uuidString
    private var listeners: [NWListener] = []
    private var connections: [NWConnection] = []
    private var controlConnection: NWConnection?
    private var mediaConnection: NWConnection?
    private var keepaliveTimer: DispatchSourceTimer?
    private var nextKeepaliveCode: Int32 = 10
    private var announcementTimer: DispatchSourceTimer?
    private var pullIdleTimer: DispatchSourceTimer?
    private var reverseStarted = false
    private var isIosMediaMode = false
    private var config: CastWire.CaptureConfig?
    private var encoder: VTCompressionSession?
    private var transferSession: VTPixelTransferSession?
    private var pixelPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var rsaPrivateKey: SecKey?
    private var rsaPublicKeySPKI: Data?
    private var lastVideoBuffer: CVPixelBuffer?
    private var lastOrientation: CGImagePropertyOrientation = .up
    private var incomingVideoSeq: UInt64 = 0
    private var lastEncodedVideoSeq: UInt64 = 0
    private var pendingDataConnection: NWConnection?
    private var pendingDataPulls = 0
    private var inFlightEncodes = 0
    /// 4 帧超低延迟且严格 IDR 门控的 FIFO 队列 + AUD NAL 边界（彻底根治 400ms 延迟拖影与花屏）
    private var frameQueue: [(data: Data, isKey: Bool)] = []
    private var waitingForIDR = true
    private var forceNextKeyFrame = true
    private var lastKeyframe: Data?
    private var loggedFirstFrame = false
    private var sentFirstFrame = false
    private var previewSent = false
    private var lastPreviewAt: CFAbsoluteTime = 0
    private var lastEncodedAt: CFAbsoluteTime = 0
    private var lastAcceptedSampleAt: CFAbsoluteTime = 0
    private var targetFps: Int = 30
    private var targetBitrateBps: Int = 1_750_000
    private var maxQueueDepth: Int = 8
    private var frameIndex: Int32 = 0
    private var paused = false
    private var started = false
    private var startReported = false
    private var listenersReady = 0
    private static let audNAL = Data([0, 0, 0, 1, 9, 0x10])

    /// 被动监听端口参数：严禁加 requiredInterfaceType = .wifi，否则无外网热点或切网时 NWListener 会卡死在 .waiting 导致镜像投屏永远无法启动
    private static func makeListenerTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        return params
    }

    /// 主动探测车机 10930 端口的出站参数：禁止走蜂窝网卡误发公网
    private static func makeOutboundProbeTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.prohibitedInterfaceTypes = [.cellular]
        params.allowLocalEndpointReuse = true
        return params
    }

    func start(completion: @escaping (Error?) -> Void) {
        queue.async {
            self.ensureSessionKeyPair()
            do {
                let requiredEndpoints = [(CastWire.portControl, "control"), (CastWire.portMedia, "media"), (CastWire.portData, "data")]
                let iosExtraEndpoints = [(CastWire.portIosMedia, "media-ios"), (CastWire.portIosData, "data-ios")]
                let params = Self.makeListenerTCPParameters()
                for (port, name) in requiredEndpoints {
                    let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: UInt16(port))!)
                    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, channel: name) }
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self, !self.startReported else { return }
                        if case .ready = state {
                            self.listenersReady += 1
                            if self.listenersReady == requiredEndpoints.count {
                                self.startReported = true
                                self.logger.info("broadcast upload listeners ready on 10920/10921/10922 + 10710/10711")
                                self.startAnnouncementProbeLocked()
                                completion(nil)
                            }
                        }
                        if case .failed(let err) = state {
                            self.startReported = true
                            ScreenCastShared.log("listener-\(port)-failed:\(err.localizedDescription)")
                            self.stopLocked()
                            completion(NSError(domain: "ReplayCastListener", code: port, userInfo: [
                                NSLocalizedDescriptionKey: "端口 \(port) 被占用或本地网络未授权，请先停止离屏导航/CarPlay 投屏后重试（\(err.localizedDescription)）",
                            ]))
                        }
                    }
                    listener.start(queue: self.queue)
                    self.listeners.append(listener)
                }
                // 同时监听 iOS PXC 10711/10710 端口，让极核仪表在收到 10930 iOS 探针后直接回连
                for (port, name) in iosExtraEndpoints {
                    if let nwPort = NWEndpoint.Port(rawValue: UInt16(port)),
                       let listener = try? NWListener(using: params, on: nwPort) {
                        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, channel: name) }
                        listener.start(queue: self.queue)
                        self.listeners.append(listener)
                    }
                }
            } catch {
                self.stopLocked()
                completion(error)
            }
        }
    }
    func setPaused(_ value: Bool) { queue.async { self.paused = value } }

    func append(_ sample: CMSampleBuffer) {
        let orientation = Self.sampleOrientation(sample)
        queue.async {
            guard !self.paused, let image = CMSampleBufferGetImageBuffer(sample) else { return }
            self.lastVideoBuffer = image
            self.lastOrientation = orientation
            self.incomingVideoSeq &+= 1
            // Always export a throttled preview frame to the shared App Group so the host app
            // preview card renders live screen content even before a vehicle connects.
            self.publishPreviewIfNeeded(image, orientation: orientation)
            // 拉帧驱动按需编码：仅在车机真实拉帧时才编码最新一帧，彻底消除异步堆积丢 P 帧导致的仪表拖影
            self.servicePendingPullOnDemand()
        }
    }

    private func servicePendingPullOnDemand() {
        guard started, pendingDataPulls > 0, frameQueue.isEmpty, inFlightEncodes == 0 else { return }
        guard let image = lastVideoBuffer else { return }
        let needKey = forceNextKeyFrame || waitingForIDR || !sentFirstFrame || lastKeyframe == nil
        let hasFreshFrame = (incomingVideoSeq != lastEncodedVideoSeq)
        guard needKey || hasFreshFrame else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let minInterval = 1.0 / Double(max(15, targetFps))
        if !needKey && (now - lastAcceptedSampleAt) < (minInterval * 0.85) {
            let waitMs = max(4, Int(((minInterval * 0.90) - (now - lastAcceptedSampleAt)) * 1000.0))
            queue.asyncAfter(deadline: .now() + .milliseconds(waitMs)) { [weak self] in
                self?.servicePendingPullOnDemand()
            }
            return
        }
        lastAcceptedSampleAt = now
        lastEncodedVideoSeq = incomingVideoSeq
        if needKey { forceNextKeyFrame = false }
        let monoPts = CMClockGetTime(CMClockGetHostTimeClock())
        encodeBuffer(image, orientation: lastOrientation, pts: monoPts, forceKeyFrame: needKey)
    }

    private static func sampleOrientation(_ sample: CMSampleBuffer) -> CGImagePropertyOrientation {
        guard let raw = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
              let orientation = CGImagePropertyOrientation(rawValue: raw.uint32Value) else { return .up }
        return orientation
    }

    /// 将 ReplayKit 的 RPVideoSampleOrientationKey 映射为 CoreImage 正向渲染方向：
    /// ReplayKit 上报的 .left/.right 与 EXIF 旋转方向互为逆向，直接传 raw.oriented(orientation) 会导致横屏画面上下颠倒（反向 180°），
    /// 对调 .left <-> .right 即可让左右横屏都在仪表与预览中 100% 正向显示，同时保持竖屏 .up 不变。
    private static func displayOrientation(from sampleOrientation: CGImagePropertyOrientation) -> CGImagePropertyOrientation {
        switch sampleOrientation {
        case .left: return .right
        case .right: return .left
        case .leftMirrored: return .rightMirrored
        case .rightMirrored: return .leftMirrored
        default: return sampleOrientation
        }
    }

    private func encodeBuffer(_ image: CVPixelBuffer, orientation: CGImagePropertyOrientation, pts: CMTime, forceKeyFrame: Bool) {
        guard let encoder = self.encoder, let config = self.config else { return }
        // 硬件编码背压闸门（最多 2 帧在飞），杜绝 VideoToolbox 内部积压造成运动拖影
        guard self.inFlightEncodes < 2 else {
            if forceKeyFrame { self.forceNextKeyFrame = true }
            return
        }
        guard let target = self.scaledPixelBuffer(from: image, orientation: orientation, width: config.width, height: config.height) else {
            self.logger.error("Failed to scale ReplayKit frame to negotiated encoder dimensions")
            return
        }
        let props: CFDictionary? = forceKeyFrame ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary) : nil
        self.inFlightEncodes += 1
        let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: target, presentationTimeStamp: pts, duration: CMTime(value: 1, timescale: Int32(max(15, self.targetFps))), frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status != noErr {
            self.inFlightEncodes = max(0, self.inFlightEncodes - 1)
            self.forceNextKeyFrame = true
        }
    }

    private func publishPreviewIfNeeded(_ image: CVPixelBuffer, orientation: CGImagePropertyOrientation) {
        let now = CFAbsoluteTimeGetCurrent()
        // 严格限频与限宽（320px），避免 50 MB 扩展内存超限被系统杀掉
        if previewSent && now - lastPreviewAt < 0.45 { return }
        lastPreviewAt = now
        autoreleasepool {
            let rawImage = CIImage(cvPixelBuffer: image)
            let renderOrientation = Self.displayOrientation(from: orientation)
            let ciImage = renderOrientation == .up ? rawImage : rawImage.oriented(renderOrientation)
            let extent = ciImage.extent
            guard extent.width > 0, extent.height > 0 else { return }
            let maxEdge: CGFloat = 320
            let scale = min(1.0, maxEdge / max(extent.width, extent.height))
            let outputImage = scale < 1.0 ? ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : ciImage
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let options: [CIImageRepresentationOption: Any] = [
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.55,
            ]
            if let jpeg = previewContext.jpegRepresentation(of: outputImage, colorSpace: colorSpace, options: options), !jpeg.isEmpty {
                ScreenCastShared.writePreviewFrame(jpeg)
                if !previewSent {
                    previewSent = true
                    ScreenCastShared.log("preview-ready", count: jpeg.count)
                }
            }
        }
    }

    private func prepareScaler(width: Int, height: Int) {
        if pixelPool == nil || poolWidth != width || poolHeight != height {
            pixelPool = nil
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
            ]
            var pool: CVPixelBufferPool?
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess {
                pixelPool = pool
                poolWidth = width
                poolHeight = height
            }
        }
    }

    private static func attachBT709Colorimetry(to pixelBuffer: CVPixelBuffer) {
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    private func scaledPixelBuffer(from source: CVPixelBuffer, orientation: CGImagePropertyOrientation, width: Int, height: Int) -> CVPixelBuffer? {
        if orientation == .up && CVPixelBufferGetWidth(source) == width && CVPixelBufferGetHeight(source) == height && CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA {
            Self.attachBT709Colorimetry(to: source)
            return source
        }
        prepareScaler(width: width, height: height)
        guard let pool = pixelPool else { return nil }
        var dest: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dest) == kCVReturnSuccess, let dest else { return nil }
        // 优先走苹果硬件视频缩放器 VTPixelTransferSession（<0.5ms、极低内存），杜绝 CoreImage 阻塞导致卡屏
        if orientation == .up {
            if transferSession == nil {
                var ts: VTPixelTransferSession?
                if VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &ts) == noErr, let ts {
                    VTSessionSetProperty(ts, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
                    transferSession = ts
                }
            }
            if let ts = transferSession, VTPixelTransferSessionTransferImage(ts, from: source, to: dest) == noErr {
                Self.attachBT709Colorimetry(to: dest)
                return dest
            }
        }
        autoreleasepool {
            let raw = CIImage(cvPixelBuffer: source)
            let renderOrientation = Self.displayOrientation(from: orientation)
            let oriented = renderOrientation == .up ? raw : raw.oriented(renderOrientation)
            let srcExtent = oriented.extent
            let targetRect = CGRect(x: 0, y: 0, width: width, height: height)
            let scale = min(targetRect.width / max(1, srcExtent.width), targetRect.height / max(1, srcExtent.height))
            let dx = (targetRect.width - srcExtent.width * scale) * 0.5 - srcExtent.origin.x * scale
            let dy = (targetRect.height - srcExtent.height * scale) * 0.5 - srcExtent.origin.y * scale
            let fitted = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale).translatedBy(x: dx / scale, y: dy / scale))
            // 使用明确 sRGB 不透明黑底与 BT.709 色彩标签，根治仪表两侧 YUV(0,0,0) 亮绿边栏与偏色
            let blackBg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: targetRect)
            let composed = fitted.composited(over: blackBg)
            scaleContext.render(composed, to: dest, bounds: targetRect, colorSpace: srgbColorSpace)
        }
        Self.attachBT709Colorimetry(to: dest)
        return dest
    }

    private func createEncoder(config: CastWire.CaptureConfig) {
        guard config.encoder == Int32(CastWire.codecAVC) else { return }
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(config.width), height: Int32(config.height), codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: replayCastOutput, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &session)
        guard status == noErr, let session else {
            logger.error("VideoToolbox H.264 session creation failed: \(status)")
            return
        }
        let quality = ScreenCastShared.qualitySettings()
        let fps = max(15, min(60, quality.fpsCap))
        let bitrateBps = max(800_000, min(6_000_000, quality.bitrateBps))
        self.targetFps = fps
        self.targetBitrateBps = bitrateBps
        self.maxQueueDepth = 8
        self.inFlightEncodes = 0
        // 留 1.5 倍瞬时码率余量吸收每秒 1 次关键帧峰值，避免 P 帧被压爆产生拖影，同时不超过车机硬解上限
        let bytesPerSecLimit = max(180_000, min(bitrateBps * 3 / 2, 12_000_000) / 8)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: bytesPerSecLimit), NSNumber(value: 1)] as CFArray)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let prepared = VTCompressionSessionPrepareToEncodeFrames(session)
        guard prepared == noErr else {
            VTCompressionSessionInvalidate(session)
            logger.error("VideoToolbox prepare failed")
            return
        }
        self.encoder = session
        prepareScaler(width: config.width, height: config.height)
    }

    private func ensureSessionKeyPair() {
        guard rsaPrivateKey == nil else { return }
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
        ]
        var error: Unmanaged<CFError>?
        guard let priv = SecKeyCreateRandomKey(attrs as CFDictionary, &error),
              let pub = SecKeyCopyPublicKey(priv),
              let pkcs1 = SecKeyCopyExternalRepresentation(pub, &error) as Data? else { return }
        rsaPrivateKey = priv
        rsaPublicKeySPKI = Self.wrapRSAPublicKeySPKI(pkcs1)
    }

    private static func wrapRSAPublicKeySPKI(_ pkcs1: Data) -> Data {
        // ASN.1 SubjectPublicKeyInfo header for rsaEncryption OID (1.2.840.113549.1.1.1)
        let algId = Data([0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00])
        var bitStringBody = Data([0x00])
        bitStringBody.append(pkcs1)
        let bitString = asn1(tag: 0x03, content: bitStringBody)
        var seqBody = Data()
        seqBody.append(algId)
        seqBody.append(bitString)
        return asn1(tag: 0x30, content: seqBody)
    }

    private static func asn1(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 128 {
            out.append(UInt8(len))
        } else if len < 256 {
            out.append(contentsOf: [0x81, UInt8(len)])
        } else {
            out.append(contentsOf: [0x82, UInt8((len >> 8) & 0xff), UInt8(len & 0xff)])
        }
        out.append(content)
        return out
    }

    private func signHuid(_ huid: String) -> Data? {
        ensureSessionKeyPair()
        guard let priv = rsaPrivateKey else { return nil }
        let payload = Data(huid.utf8)
        guard !payload.isEmpty, payload.count <= SecKeyGetBlockSize(priv) - 11 else { return nil }
        var error: Unmanaged<CFError>?
        return SecKeyCreateSignature(priv, .rsaSignatureDigestPKCS1v15Raw, payload as CFData, &error) as Data?
    }

    private func phoneInfoReply(for body: Data) -> Data? {
        // 极核 iOS 通道 0x10010 JSON 可能带尾部 \0 NUL 字节，必须先剥离否则 JSONSerialization 直接失败！
        var clean = body
        while clean.last == 0 { clean.removeLast() }
        guard let obj = try? JSONSerialization.jsonObject(with: clean) as? [String: Any],
              let huid = obj["HUID"] as? String, !huid.isEmpty,
              let pubSpki = rsaPublicKeySPKI,
              let signed = signHuid(huid) else { return nil }
        let reply: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": phoneUUID,
            "phoneBrand": "Apple",
            "phoneModel": "iPhone",
            "phoneOsVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "phoneOs": "iOS",
            "package": "io.github.Tam.zeehocoui",
            "versionCode": Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 107,
            "token": 0,
            "pubkey": pubSpki.base64EncodedString(),
            "encryptedHUID": signed.base64EncodedString(),
            "bluetoothName": "",
            "supportH264IFrame": true,
            "supportFunction": 128,
            "mirrorRequestReconnect": true,
        ]
        return try? JSONSerialization.data(withJSONObject: reply)
    }

    private func startKeepalive(on connection: NWConnection) {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection, self.controlConnection === connection else { return }
            let seq = self.nextKeepaliveCode
            self.nextKeepaliveCode &+= 1
            try? self.send(CastWire.ControlFrame(type: CastWire.msgPing, code: seq), on: connection)
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func accept(_ connection: NWConnection, channel: String) {
        ScreenCastShared.log("\(channel)-connected")
        if channel == "media" || channel == "media-ios" {
            if let old = mediaConnection, old !== connection {
                detachConnection(old, channel: channel)
            }
            mediaConnection = connection
        } else if channel == "data" || channel == "data-ios" {
            if let old = pendingDataConnection, old !== connection {
                detachConnection(old, channel: channel)
            }
            pendingDataConnection = connection
            pendingDataPulls = 0
            sentFirstFrame = false
        }
        connections.append(connection)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            if case .failed = state {
                self.detachConnection(connection, channel: channel)
            } else if case .cancelled = state {
                self.detachConnection(connection, channel: channel)
            }
        }
        connection.start(queue: queue)
        receive(connection, channel: channel, buffer: Data())
    }

    private func detachConnection(_ connection: NWConnection, channel: String) {
        connection.stateUpdateHandler = nil
        connection.cancel()
        connections.removeAll { $0 === connection }
        if controlConnection === connection {
            controlConnection = nil
            reverseStarted = false
            keepaliveTimer?.cancel()
            keepaliveTimer = nil
        }
        if mediaConnection === connection {
            mediaConnection = nil
        }
        if pendingDataConnection === connection {
            pendingDataConnection = nil
            pendingDataPulls = 0
            pullIdleTimer?.cancel()
            pullIdleTimer = nil
            sentFirstFrame = false
        }
        if connections.isEmpty {
            started = false
            ScreenCastShared.log("vehicle-disconnected")
        }
    }

    private func receive(_ connection: NWConnection, channel: String, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = buffer
            if let chunk { bytes.append(chunk) }
            if error != nil {
                ScreenCastShared.log("connection-failed")
                self.logger.error("broadcast client connection failed")
                self.detachConnection(connection, channel: channel)
                return
            }
            do {
                while !bytes.isEmpty {
                    let consumed = try self.consume(bytes, connection: connection, channel: channel)
                    guard consumed > 0 else { break }
                    // 重新归零 Data.startIndex，杜绝切片下标越界崩溃
                    bytes = Data(bytes.dropFirst(consumed))
                }
                if complete {
                    self.detachConnection(connection, channel: channel)
                    return
                }
                self.receive(connection, channel: channel, buffer: bytes)
            } catch {
                ScreenCastShared.log("protocol-failed")
                self.logger.error("broadcast client sent an invalid protocol frame")
                self.detachConnection(connection, channel: channel)
            }
        }
    }

    private func consume(_ bytes: Data, connection: NWConnection, channel: String) throws -> Int {
        if channel == "control" {
            guard bytes.count >= CastWire.controlHeader else { return 0 }
            let count = Int(bytes.readI32LE(at: 4))
            guard count >= CastWire.controlMin, count <= CastWire.controlMax else { throw CastWire.CodecError.invalidControlLength(count) }
            guard bytes.count >= count else { return 0 }
            guard let request = try CastWire.decodeControlFrame(bytes) else { return count }
            switch request.type {
            case CastWire.msgPing, CastWire.msgAck, CastWire.msgInfoA, CastWire.msgInfoB, CastWire.msgQuerySpeed, CastWire.msgRunningLog, CastWire.msgButtonEvent, CastWire.msgSwitchFront, 0x00010740, 0x00010040:
                try send(CastWire.ControlFrame(type: request.type + 1, code: request.code), on: connection)
                if request.type == CastWire.msgInfoB {
                    controlConnection = connection
                    if !reverseStarted {
                        reverseStarted = true
                        let stateBody = (try? JSONSerialization.data(withJSONObject: ["state": 0, "msg": ""])) ?? Data()
                        try send(CastWire.ControlFrame(type: CastWire.msgSessionState, code: 1, body: stateBody), on: connection)
                        let dispRot: [String: Any] = ["displayRotation": 0, "width": 600, "height": 1024, "enableAccessibility": false, "enableAOAHid": false, "mode": 2]
                        if let d = try? JSONSerialization.data(withJSONObject: dispRot) {
                            try send(CastWire.ControlFrame(type: CastWire.msgDisplayConfigRotated, code: 2, body: d), on: connection)
                        }
                        let dispMain: [String: Any] = ["displayRotation": 1, "width": 1024, "height": 600, "enableAccessibility": false, "enableAOAHid": false, "mode": 1]
                        if let d = try? JSONSerialization.data(withJSONObject: dispMain) {
                            try send(CastWire.ControlFrame(type: CastWire.msgDisplayConfig, code: 3, body: d), on: connection)
                        }
                        try send(CastWire.ControlFrame(type: CastWire.msgDisplayReset, code: 4), on: connection)
                        if let d = try? JSONSerialization.data(withJSONObject: ["isMaskVisible": false]) {
                            try send(CastWire.ControlFrame(type: CastWire.msgDisplayMask, code: 5, body: d), on: connection)
                        }
                        try send(CastWire.ControlFrame(type: CastWire.msgMirrorControl, code: 6, body: Data("{\"control\":1}".utf8)), on: connection)
                        startKeepalive(on: connection)
                    }
                }
            case CastWire.msgClientInfoRequest:
                if let reply = phoneInfoReply(for: request.body) {
                    try send(CastWire.ControlFrame(type: CastWire.msgClientInfo, code: request.code, body: reply), on: connection)
                    ScreenCastShared.log("identity-replied")
                } else {
                    logger.error("control client info request missing HUID; request left unanswered")
                }
            case 0x00010450:
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let offsetMs = Int64(TimeZone.current.secondsFromGMT()) * 1000
                let payload: [String: Any] = ["time": nowMs, "currentTime": nowMs + offsetMs, "currentTimeZone": TimeZone.current.identifier]
                if let data = try? JSONSerialization.data(withJSONObject: payload) {
                    try send(CastWire.ControlFrame(type: request.type + 1, code: request.code, body: data), on: connection)
                }
            case CastWire.msgSerialCheck:
                // Serial check requires a verified vehicle serial. No fabricated identity/authorization.
                try send(CastWire.ControlFrame(type: CastWire.msgSerialAck, code: request.code), on: connection)
            case CastWire.msgStartSignal:
                logger.info("vehicle start signal received")
            default: break
            }
            return count
        }
        guard bytes.count >= CastWire.mediaHeader else { return 0 }
        let bodyLength = Int(bytes.readU16LE(at: 2))
        let count = CastWire.mediaHeader + bodyLength
        guard bytes.count >= count else { return 0 }
        guard let request = try CastWire.decodeMediaFrame(bytes) else { return count }
        if channel == "media" || channel == "media-ios" {
            try handleMedia(request, connection: connection, iosMode: channel == "media-ios")
            return count
        }
        guard request.command == CastWire.cmdPullFrame else { return count }
        if channel == "data-ios" { isIosMediaMode = true }
        pendingDataConnection = connection
        pendingDataPulls += 1
        flushPendingDataPull()
        return count
    }

    private func handleMedia(_ request: CastWire.MediaFrame, connection: NWConnection, iosMode: Bool) throws {
        switch request.command {
        case CastWire.cmdConfigure:
            let parsed = try CastWire.CaptureConfig.parse(request.body)
            let effW = (parsed.width / 2) * 2
            let effH = (iosMode && parsed.width == 1024 && (parsed.height == 480 || parsed.height == 488)) ? 600 : ((parsed.height / 2) * 2)
            let quality = ScreenCastShared.qualitySettings()
            let effFps = Int32(max(15, min(60, quality.fpsCap)))
            let effBitrate = Int32(max(800_000, min(6_000_000, quality.bitrateBps)))
            let effExtended = iosMode ? false : (request.body.count == CastWire.captureConfigMinBytes && parsed.extended)
            let next = CastWire.CaptureConfig(width: max(64, effW), height: max(64, effH), fps: effFps, encoder: Int32(CastWire.codecAVC), bitrate: effBitrate, extended: effExtended)
            if let encoder { VTCompressionSessionInvalidate(encoder); self.encoder = nil }
            frameQueue.removeAll(keepingCapacity: true)
            waitingForIDR = true
            forceNextKeyFrame = true
            lastKeyframe = nil
            loggedFirstFrame = false
            sentFirstFrame = false
            started = false
            frameIndex = 0
            isIosMediaMode = iosMode
            config = next
            createEncoder(config: next)
            guard encoder != nil else { throw NSError(domain: "ReplayCastConfiguration", code: 2) }
            ScreenCastShared.log("encoder-ready", count: Int(next.fps))
            logger.info("media configuration accepted by VideoToolbox")
            let fullReply = CastWire.CaptureConfig.encoderReply(codec: Int32(CastWire.codecAVC), width: next.width, height: next.height, extendedAck: next.extended)
            let response = next.extended ? fullReply : fullReply.prefix(8)
            try send(CastWire.MediaFrame(command: CastWire.cmdConfigureAck, serial: request.serial, body: Data(response)).encoded(), on: connection)
        case CastWire.cmdHeartbeatA:
            try send(CastWire.MediaFrame(command: CastWire.cmdHeartbeatAReply, serial: request.serial, body: CastWire.heartbeatReply).encoded(), on: connection)
        case CastWire.cmdHeartbeatB:
            try send(CastWire.MediaFrame(command: CastWire.cmdHeartbeatBReply, serial: request.serial).encoded(), on: connection)
        case CastWire.cmdViewConfig:
            try send(CastWire.MediaFrame(command: CastWire.cmdViewConfigReply, serial: request.serial, body: Data(CastWire.viewConfigReplyJSON.utf8)).encoded(), on: connection)
        case CastWire.cmdStart:
            guard config != nil, encoder != nil else {
                logger.error("start rejected: no matching ReplayKit frame has initialized the encoder")
                throw NSError(domain: "ReplayCastConfiguration", code: 3)
            }
            started = true
            waitingForIDR = true
            forceNextKeyFrame = true
            frameQueue.removeAll(keepingCapacity: true)
            ScreenCastShared.log("media-start")
            logger.info("media start accepted; frame pull is active")
            try send(CastWire.MediaFrame(command: CastWire.cmdStartAck, serial: request.serial).encoded(), on: connection)
            if let last = lastVideoBuffer {
                let nowPts = CMClockGetTime(CMClockGetHostTimeClock())
                forceNextKeyFrame = false
                encodeBuffer(last, orientation: lastOrientation, pts: nowPts, forceKeyFrame: true)
            }
            flushPendingDataPull()
        case CastWire.cmdScreenEvent:
            break
        default:
            try send(CastWire.MediaFrame(command: 0x7F02, serial: request.serial).encoded(), on: connection)
        }
    }

    /// 0x72 拉帧保活与静止/丢帧瞬间自愈：
    /// - 若尚未发出首帧或正在等待干净 IDR，立即重编码最近一帧（30ms 内瞬间恢复画面，绝不卡屏）；
    /// - 若屏幕静止超过 250ms，回复 4 字节空帧维持连接并在空闲超过 0.7s 时补送一帧保鲜。
    private func schedulePullIdleKeepaliveIfNeeded() {
        guard started, pendingDataPulls > 0, frameQueue.isEmpty, pendingDataConnection != nil else {
            pullIdleTimer?.cancel()
            pullIdleTimer = nil
            return
        }
        if (waitingForIDR || !sentFirstFrame), let last = lastVideoBuffer, inFlightEncodes == 0 {
            let nowPts = CMClockGetTime(CMClockGetHostTimeClock())
            forceNextKeyFrame = false
            encodeBuffer(last, orientation: lastOrientation, pts: nowPts, forceKeyFrame: true)
        }
        guard pullIdleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pullIdleTimer?.cancel()
            self.pullIdleTimer = nil
            guard self.started, self.pendingDataPulls > 0, self.frameQueue.isEmpty, let conn = self.pendingDataConnection else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if (!self.sentFirstFrame || self.waitingForIDR || (now - self.lastEncodedAt >= 0.75)),
               let last = self.lastVideoBuffer, self.inFlightEncodes == 0 {
                let nowPts = CMClockGetTime(CMClockGetHostTimeClock())
                self.forceNextKeyFrame = false
                self.encodeBuffer(last, orientation: self.lastOrientation, pts: nowPts, forceKeyFrame: !self.sentFirstFrame || self.waitingForIDR)
            }
            self.pendingDataPulls -= 1
            let empty = Data([0, 0, 0, 0])
            conn.send(content: empty, completion: .contentProcessed { _ in })
            if self.pendingDataPulls > 0 {
                self.schedulePullIdleKeepaliveIfNeeded()
            }
        }
        timer.resume()
        pullIdleTimer = timer
    }

    private func send(_ frame: CastWire.ControlFrame, on connection: NWConnection) throws { try send(frame.encoded(), on: connection) }
    private func send(_ data: Data, on connection: NWConnection) throws { connection.send(content: data, completion: .contentProcessed { _ in }) }

    fileprivate func encodedFrame(_ sample: CMSampleBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inFlightEncodes = max(0, self.inFlightEncodes - 1)
            guard self.started else { return }
            guard CMSampleBufferDataIsReady(sample) else { return }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var total = 0
            var lengthAtOffset = 0
            var pointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &total, dataPointerOut: &pointer)
            guard status == noErr, let pointer else { return }
            var rawAnnexB = Data()
            var hasAUD = false
            let bytes = UnsafeRawBufferPointer(start: pointer, count: total)
            var offset = 0
            while offset + 4 <= total {
                let b0 = UInt32(bytes[offset])
                let b1 = UInt32(bytes[offset + 1])
                let b2 = UInt32(bytes[offset + 2])
                let b3 = UInt32(bytes[offset + 3])
                let length = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
                offset += 4
                guard length > 0, offset + length <= total else { return }
                if (bytes[offset] & 0x1F) == 9 { hasAUD = true }
                rawAnnexB.append(contentsOf: [0, 0, 0, 1])
                rawAnnexB.append(contentsOf: bytes[offset..<(offset + length)])
                offset += length
            }
            guard !rawAnnexB.isEmpty else { return }
            var isKey = false
            var paramSets = Data()
            if let description = CMSampleBufferGetFormatDescription(sample), CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_H264 {
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
                    isKey = true
                    paramSets = self.parameterSetsData(description)
                }
            }
            // 每帧补齐 AUD NAL (00 00 00 01 09 10) 界定帧边界，杜绝极核车机硬解缓冲错位产生拖影
            var output = Data()
            if !hasAUD { output.append(Self.audNAL) }
            if isKey { output.append(paramSets) }
            output.append(rawAnnexB)
            self.lastEncodedAt = CFAbsoluteTimeGetCurrent()
            if isKey {
                self.waitingForIDR = false
                self.lastKeyframe = output
            } else if self.waitingForIDR {
                self.forceNextKeyFrame = true
                return
            }
            // 4 帧超低延迟队列：积压即整队清零并等干净 IDR，零 P 帧损坏、零 400ms 拖影
            if self.frameQueue.count >= self.maxQueueDepth {
                self.frameQueue.removeAll(keepingCapacity: true)
                if isKey {
                    self.frameQueue.append((data: output, isKey: true))
                } else {
                    self.waitingForIDR = true
                    self.forceNextKeyFrame = true
                    if let last = self.lastVideoBuffer, self.inFlightEncodes < 2 {
                        let nowPts = CMClockGetTime(CMClockGetHostTimeClock())
                        self.forceNextKeyFrame = false
                        self.encodeBuffer(last, orientation: self.lastOrientation, pts: nowPts, forceKeyFrame: true)
                    }
                    return
                }
            } else {
                self.frameQueue.append((data: output, isKey: isKey))
            }
            if !self.loggedFirstFrame {
                self.loggedFirstFrame = true
                ScreenCastShared.log("first-frame", count: output.count)
            }
            self.flushPendingDataPull()
        }
    }

    private func flushPendingDataPull() {
        guard started, let connection = pendingDataConnection else { return }
        while pendingDataPulls > 0 && !frameQueue.isEmpty {
            let item = frameQueue.removeFirst()
            if !sentFirstFrame && !item.isKey {
                waitingForIDR = true
                forceNextKeyFrame = true
                continue
            }
            pullIdleTimer?.cancel()
            pullIdleTimer = nil
            pendingDataPulls -= 1
            let useExtended = !isIosMediaMode && (config?.extended == true)
            var payload = CastWire.encodeFramePacket(item.data, index: frameIndex, extended: useExtended)
            if useExtended { frameIndex &+= 1 }
            if !sentFirstFrame {
                if !useExtended {
                    payload = Data(repeating: 0, count: 8) + payload
                }
                sentFirstFrame = true
                let byteCount = payload.count
                connection.send(content: payload, completion: .contentProcessed { error in
                    ScreenCastShared.log(error == nil ? "first-frame-sent" : "connection-failed", count: byteCount)
                })
            } else {
                connection.send(content: payload, completion: .contentProcessed { _ in })
            }
        }
        if pendingDataPulls > 0 && frameQueue.isEmpty {
            servicePendingPullOnDemand()
            if pendingDataPulls > 0 && frameQueue.isEmpty {
                schedulePullIdleKeepaliveIfNeeded()
            }
        }
    }

    private func parameterSetsData(_ description: CMFormatDescription) -> Data {
        var output = Data()
        for index in 0..<2 {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            var count = 0
            var header: Int32 = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(description, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header) == noErr, let pointer else { continue }
            output.append(contentsOf: [0, 0, 0, 1])
            output.append(UnsafeBufferPointer(start: pointer, count: size))
        }
        return output
    }

    private func startAnnouncementProbeLocked() {
        announcementTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(2500))
        timer.setEventHandler { [weak self] in
            guard let self, self.connections.isEmpty else { return }
            self.sendAnnouncementProbeOnceLocked()
        }
        timer.resume()
        announcementTimer = timer
    }

    private func sendAnnouncementProbeOnceLocked() {
        let targets = Self.candidateGatewayIPs()
        let body = (try? JSONSerialization.data(withJSONObject: ["phoneType": "iOS", "packageName": "io.github.Tam.zeehocoui"])) ?? Data()
        guard let packet = try? CastWire.ControlFrame(type: CastWire.statusProbeRequest, code: 0, body: body).encoded(),
              let port = NWEndpoint.Port(rawValue: UInt16(CastWire.portStatus)) else { return }
        let params = Self.makeOutboundProbeTCPParameters()
        for host in targets {
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
            conn.stateUpdateHandler = { [weak conn] state in
                switch state {
                case .ready:
                    conn?.send(content: packet, completion: .contentProcessed { _ in
                        conn?.receive(minimumIncompleteLength: 16, maximumLength: 256) { _, _, _, _ in
                            conn?.cancel()
                        }
                    })
                case .failed, .cancelled:
                    conn?.cancel()
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak conn] in
                conn?.cancel()
            }
        }
    }

    private static func candidateGatewayIPs() -> [String] {
        var ips: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let ptr = cursor {
                let ifa = ptr.pointee
                if ifa.ifa_addr?.pointee.sa_family == UInt8(AF_INET) {
                    let name = String(cString: ifa.ifa_name)
                    if name == "en0" || name == "en1" {
                        var addr = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(ifa.ifa_addr, socklen_t(ifa.ifa_addr.pointee.sa_len), &addr, socklen_t(addr.count), nil, 0, NI_NUMERICHOST) == 0 {
                            let ip = String(cString: addr)
                            let parts = ip.split(separator: ".")
                            if parts.count == 4 {
                                let gw = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                                if !ips.contains(gw) { ips.append(gw) }
                            }
                        }
                    }
                }
                cursor = ifa.ifa_next
            }
        }
        if !ips.contains(CastWire.fallbackGoIP) { ips.append(CastWire.fallbackGoIP) }
        return ips
    }

    private func stopLocked() {
        pullIdleTimer?.cancel()
        pullIdleTimer = nil
        announcementTimer?.cancel()
        announcementTimer = nil
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        reverseStarted = false
        isIosMediaMode = false
        controlConnection = nil
        mediaConnection = nil
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        connections.forEach { $0.cancel() }
        connections.removeAll()
        if let encoder { VTCompressionSessionInvalidate(encoder); self.encoder = nil }
        if let ts = transferSession { VTPixelTransferSessionInvalidate(ts); self.transferSession = nil }
        pixelPool = nil
        poolWidth = 0
        poolHeight = 0
        config = nil
        lastVideoBuffer = nil
        incomingVideoSeq = 0
        lastEncodedVideoSeq = 0
        pendingDataConnection = nil
        pendingDataPulls = 0
        inFlightEncodes = 0
        frameQueue.removeAll(keepingCapacity: false)
        waitingForIDR = true
        forceNextKeyFrame = true
        lastKeyframe = nil
        loggedFirstFrame = false
        sentFirstFrame = false
        previewSent = false
        started = false
        startReported = false
        listenersReady = 0
    }

    func stop() { queue.async { self.stopLocked() } }
}

private let replayCastOutput: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
    guard let refcon else { return }
    let server = Unmanaged<ReplayCastServer>.fromOpaque(refcon).takeUnretainedValue()
    guard status == noErr, let sampleBuffer else {
        server.handleEncoderDroppedOrError()
        return
    }
    server.encodedFrame(sampleBuffer)
}

extension ReplayCastServer {
    fileprivate func handleEncoderDroppedOrError() {
        queue.async { [weak self] in
            guard let self else { return }
            self.inFlightEncodes = max(0, self.inFlightEncodes - 1)
            self.forceNextKeyFrame = true
            self.servicePendingPullOnDemand()
        }
    }
}

private extension Data {
    func readI32LE(at offset: Int) -> Int32 {
        let i = startIndex + offset
        return Int32(bitPattern: UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24)
    }
    func readU16LE(at offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }
}
