import AVFoundation
import CoreMedia
import CoreVideo
import UIKit
import VideoToolbox

/// 全局线程安全的 CarPlay 视频解码中心：
/// - 独立后台串口通过 VideoToolbox 将 CarPlay H.264/HEVC 码流解成未压缩 `CVPixelBuffer`；
/// - 手机内嵌卡片与全屏触控各自持有独立的 `CarPlayPixelPreviewView`，互不抢夺/重挂 UIView，彻底根治进退全屏卡死与黑屏；
/// - 未压缩帧天然无 P 帧依赖，任何显示层刷新/窗口切换/旋屏均可零等待瞬间恢复画面，不再因等待 IDR 永久冻屏；
/// - 若解码器在后台/锁屏被系统回收（-12903），自动每 1.0 秒周期请求关键帧直至自愈。
final class CarPlayDecodedFrameHub {
    static let shared = CarPlayDecodedFrameHub()

    private let decodeQueue = DispatchQueue(label: "io.github.Tam.zeehocoui.carplay.previewdec", qos: .userInteractive)
    private let stateLock = NSLock()

    private var latestBuffer: CVPixelBuffer?
    private var latestSeq: UInt64 = 0
    private var latestSize: CGSize = CGSize(width: 1024, height: 600)

    private var parameters: VideoParameterSets?
    private var format: CMVideoFormatDescription?
    private var decoder: VTDecompressionSession?
    private var usingSoftwareDecoder = false
    private var awaitingKeyframe = false
    private var reportedFirstFrame = false
    private var lastKeyframeRequestAt: CFTimeInterval = 0

    var onFirstFrameReady: (() -> Void)?
    private var decodedFrameSink: ((CVPixelBuffer) -> Void)?
    var onKeyframeNeeded: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    private init() {}

    func setDecodedFrameSink(_ sink: ((CVPixelBuffer) -> Void)?) {
        stateLock.lock()
        decodedFrameSink = sink
        stateLock.unlock()
    }

    func latestFrameSnapshot() -> (buffer: CVPixelBuffer, seq: UInt64, size: CGSize)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let buf = latestBuffer else { return nil }
        return (buf, latestSeq, latestSize)
    }

    func currentVideoSize() -> CGSize {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestSize
    }

    func reset() {
        stateLock.lock()
        latestBuffer = nil
        latestSeq &+= 1
        latestSize = CGSize(width: 1024, height: 600)
        stateLock.unlock()

        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.invalidateDecoderLocked()
            self.parameters = nil
            self.format = nil
            self.usingSoftwareDecoder = false
            self.awaitingKeyframe = false
            self.reportedFirstFrame = false
            self.lastKeyframeRequestAt = 0
        }
    }

    func enqueue(accessUnit: Data, codec: VideoCodec) {
        guard !accessUnit.isEmpty else { return }
        decodeQueue.async { [weak self] in
            self?.decodeAccessUnitLocked(accessUnit, codec: codec)
        }
    }

    private func invalidateDecoderLocked() {
        if let dec = decoder {
            _ = VTDecompressionSessionWaitForAsynchronousFrames(dec)
            VTDecompressionSessionInvalidate(dec)
            decoder = nil
        }
    }

    private func requestKeyframeThrottledLocked(reason: String) {
        let now = CACurrentMediaTime()
        guard now - lastKeyframeRequestAt >= 1.0 else { return }
        lastKeyframeRequestAt = now
        let cb = onKeyframeNeeded
        DispatchQueue.main.async {
            cb?(reason)
        }
    }

    private func makeFormatLocked(_ sets: VideoParameterSets) -> CMVideoFormatDescription? {
        let units = sets.ordered.map { $0 as NSData }
        let pointers = units.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = units.map(\.length)
        var desc: CMVideoFormatDescription?
        let status: OSStatus
        switch sets.codec {
        case .h264:
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &desc
            )
        case .h265:
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &desc
            )
        }
        guard status == noErr else { return nil }
        return desc
    }

    private func recreateDecoderLocked(format: CMVideoFormatDescription, preferSoftware: Bool = false) -> Bool {
        invalidateDecoderLocked()
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: carPlayHubDecodeOutput,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        func createSession(software: Bool) -> (OSStatus, VTDecompressionSession?) {
            var spec: CFDictionary?
            if software, #available(iOS 17.0, *) {
                spec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false] as CFDictionary
            }
            var session: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: format,
                decoderSpecification: spec,
                imageBufferAttributes: attrs as CFDictionary,
                outputCallback: &callback,
                decompressionSessionOut: &session
            )
            return (status, session)
        }
        var (status, session) = createSession(software: preferSoftware)
        var actualSoftware = preferSoftware
        if (status != noErr || session == nil) && !preferSoftware {
            (status, session) = createSession(software: true)
            actualSoftware = true
        }
        guard status == noErr, let session else { return false }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        decoder = session
        usingSoftwareDecoder = actualSoftware
        return true
    }

    private func decodeAccessUnitLocked(_ accessUnit: Data, codec: VideoCodec) {
        guard let units = try? AnnexB.units(in: accessUnit), !units.isEmpty else { return }
        if parameters?.codec != codec {
            parameters = VideoParameterSets(codec: codec)
            format = nil
            invalidateDecoderLocked()
        }
        var picture: [Data] = []
        var changed = false
        for unit in units {
            if codec.parameterSet(unit) != nil {
                if parameters?.absorb(unit) == true { changed = true }
            } else {
                picture.append(unit)
            }
        }
        let isKey = picture.contains { codec.isRandomAccess($0) }

        if changed || format == nil || decoder == nil {
            guard let sets = parameters, sets.isComplete, let newFmt = makeFormatLocked(sets) else {
                if !picture.isEmpty {
                    awaitingKeyframe = true
                    requestKeyframeThrottledLocked(reason: "等待视频参数集与关键帧")
                }
                return
            }
            if changed || format == nil {
                format = newFmt
                let dims = CMVideoFormatDescriptionGetDimensions(newFmt)
                if dims.width > 1 && dims.height > 1 {
                    stateLock.lock()
                    latestSize = CGSize(width: Int(dims.width), height: Int(dims.height))
                    stateLock.unlock()
                }
                if !recreateDecoderLocked(format: newFmt, preferSoftware: false) {
                    awaitingKeyframe = true
                    requestKeyframeThrottledLocked(reason: "预览解码器初始化重试")
                    return
                }
                awaitingKeyframe = !isKey
            } else if decoder == nil {
                guard isKey else {
                    awaitingKeyframe = true
                    requestKeyframeThrottledLocked(reason: "预览解码器恢复等待关键帧")
                    return
                }
                guard recreateDecoderLocked(format: newFmt, preferSoftware: usingSoftwareDecoder) else {
                    awaitingKeyframe = true
                    requestKeyframeThrottledLocked(reason: "预览解码器重建重试")
                    return
                }
                awaitingKeyframe = false
            }
        }

        guard !picture.isEmpty, let format, let decoder else { return }
        if awaitingKeyframe {
            guard isKey else {
                requestKeyframeThrottledLocked(reason: "预览等待关键帧恢复")
                return
            }
            awaitingKeyframe = false
        }

        guard let lengthPrefixed = try? AnnexB.lengthPrefixed(picture), !lengthPrefixed.isEmpty else { return }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: lengthPrefixed.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: lengthPrefixed.count,
            flags: 0,
            blockBufferOut: &block
        )
        guard status == noErr, let block else { return }
        status = lengthPrefixed.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: lengthPrefixed.count)
        }
        guard status == noErr else { return }

        var sample: CMSampleBuffer?
        var size = lengthPrefixed.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { return }

        var flagsOut = VTDecodeInfoFlags()
        let decStatus = VTDecompressionSessionDecodeFrame(
            decoder,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback],
            frameRefcon: nil,
            infoFlagsOut: &flagsOut
        )
        if decStatus == noErr {
            _ = VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        } else {
            let preferSoftNext = !usingSoftwareDecoder && (decStatus == kVTInvalidSessionErr || decStatus == -8969)
            invalidateDecoderLocked()
            usingSoftwareDecoder = preferSoftNext
            awaitingKeyframe = true
            let logCb = onLog
            DispatchQueue.main.async {
                logCb?("CarPlay 解码会话恢复（\(decStatus)\(preferSoftNext ? "，已切换软件解码保活" : "")）")
            }
            requestKeyframeThrottledLocked(reason: "预览解码恢复（\(decStatus)）")
        }
    }

    fileprivate func handleDecodedBuffer(_ imageBuffer: CVPixelBuffer) {
        let w = CVPixelBufferGetWidth(imageBuffer)
        let h = CVPixelBufferGetHeight(imageBuffer)
        stateLock.lock()
        latestBuffer = imageBuffer
        latestSeq &+= 1
        if w > 1 && h > 1 {
            latestSize = CGSize(width: w, height: h)
        }
        let frameSink = decodedFrameSink
        stateLock.unlock()

        frameSink?(imageBuffer)

        if !reportedFirstFrame {
            reportedFirstFrame = true
            let cb = onFirstFrameReady
            let logCb = onLog
            DispatchQueue.main.async {
                logCb?("手机端 CarPlay 首帧解码就绪（\(w)×\(h)）")
                cb?()
            }
        }
    }
}

private let carPlayHubDecodeOutput: VTDecompressionOutputCallback = { refcon, _, status, _, imageBuffer, _, _ in
    guard status == noErr, let refcon, let imageBuffer else { return }
    let hub = Unmanaged<CarPlayDecodedFrameHub>.fromOpaque(refcon).takeUnretainedValue()
    hub.handleDecodedBuffer(imageBuffer)
}

/// 独立轻量 CarPlay 预览与多点触控视图（卡片和全屏各自持有一个实例，互不抢夺层级）：
/// 直接把未压缩 `CVPixelBuffer` 通过 `CMSampleBufferCreateReadyWithImageBuffer` 推给 `AVSampleBufferDisplayLayer`，
/// 窗口切换/横竖屏旋转/退回前台 0 毫秒恢复最新画面，绝不冻屏！
final class CarPlayPixelPreviewView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private var displayLink: CADisplayLink?
    private var linkProxy: LinkProxy?
    private var activeObserver: NSObjectProtocol?
    private var lastRenderedSeq: UInt64 = 0
    private var videoSize = CGSize(width: 1024, height: 600)

    private var fingers: [ObjectIdentifier: (id: Int, touch: UITouch)] = [:]
    private var nextFingerID = 0

    var onTouches: (([TouchPoint]) -> Void)?

    private lazy var touchOwnershipGestureRecognizer: UILongPressGestureRecognizer = {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(holdTouchOwnership(_:)))
        gesture.minimumPressDuration = 0
        gesture.allowableMovement = 10_000
        gesture.cancelsTouchesInView = false
        return gesture
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
        stopDisplayLink()
    }

    private func commonInit() {
        backgroundColor = .black
        isOpaque = true
        clipsToBounds = true
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.isOpaque = true
        addGestureRecognizer(touchOwnershipGestureRecognizer)
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.window != nil else { return }
            self.lastRenderedSeq = 0
            if self.displayLayer.status == .failed || self.displayLayer.requiresFlushToResumeDecoding {
                self.displayLayer.flush()
            }
            self.renderLatestIfNeeded(force: true)
        }
    }

    @objc private func holdTouchOwnership(_ gesture: UILongPressGestureRecognizer) {
        // 阻止外层 ScrollView 在拖动地图/滑动屏幕时抢走触控事件
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            releaseAllTouches()
            stopDisplayLink()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            // 每次切入窗口（含进入全屏与退出全屏返回卡片）强制重绘最近一帧，0ms 恢复画面绝不黑屏/卡死
            lastRenderedSeq = 0
            if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
                displayLayer.flush()
            }
            renderLatestIfNeeded(force: true)
            startDisplayLink()
        } else {
            stopDisplayLink()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil && !bounds.isEmpty {
            renderLatestIfNeeded(force: false)
        }
    }

    func reset() {
        releaseAllTouches()
        lastRenderedSeq = 0
        displayLayer.flushAndRemoveImage()
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let proxy = LinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(LinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 30)
        link.add(to: .main, forMode: .common)
        linkProxy = proxy
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        linkProxy = nil
    }

    fileprivate func tick() {
        guard window != nil, !isHidden, !bounds.isEmpty else { return }
        let needsRecovery = displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding
        if needsRecovery {
            displayLayer.flush()
            lastRenderedSeq = 0
        }
        renderLatestIfNeeded(force: needsRecovery)
    }

    private func renderLatestIfNeeded(force: Bool) {
        guard let snap = CarPlayDecodedFrameHub.shared.latestFrameSnapshot() else { return }
        if !force && snap.seq == lastRenderedSeq { return }
        lastRenderedSeq = snap.seq
        videoSize = snap.size
        enqueuePixelBuffer(snap.buffer)
    }

    private func enqueuePixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &fmt
        ) == noErr, let fmt else { return }

        // 使用 .zero 并在 SampleAttachmentsArray[0]（样本级附件字典，而非 buffer 级 CMSetAttachment）
        // 写入 kCMSampleAttachmentKey_DisplayImmediately = true，彻底根治 AVSampleBufferDisplayLayer
        // 因 HostTime 远超默认 0s 时间基准而把帧排到数天后导致的手机端纯黑屏！
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: fmt,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr, let sample else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately as String] = true
        }

        if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
        }
        displayLayer.enqueue(sample)
    }

    private func normalized(_ touch: UITouch) -> CGPoint? {
        let size = videoSize.width > 1 && videoSize.height > 1 ? videoSize : CarPlayDecodedFrameHub.shared.currentVideoSize()
        let rect = AVMakeRect(aspectRatio: size, insideRect: bounds)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let pt = touch.location(in: self)
        return CGPoint(
            x: min(max((pt.x - rect.minX) / rect.width, 0), 1),
            y: min(max((pt.y - rect.minY) / rect.height, 0), 1)
        )
    }

    private func publishTouches() {
        let points = fingers.values.sorted { $0.id < $1.id }.compactMap { finger in
            normalized(finger.touch).map { TouchPoint(id: finger.id, x: $0.x, y: $0.y) }
        }
        onTouches?(points)
    }

    func releaseAllTouches() {
        guard !fingers.isEmpty else { return }
        fingers.removeAll()
        onTouches?([])
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            fingers[ObjectIdentifier(touch)] = (nextFingerID, touch)
            nextFingerID = (nextFingerID + 1) & 0xFF
        }
        publishTouches()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        publishTouches()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { fingers.removeValue(forKey: ObjectIdentifier($0)) }
        publishTouches()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { fingers.removeValue(forKey: ObjectIdentifier($0)) }
        publishTouches()
    }

    private final class LinkProxy: NSObject {
        weak var target: CarPlayPixelPreviewView?
        init(target: CarPlayPixelPreviewView) { self.target = target }
        @objc func tick(_ link: CADisplayLink) { target?.tick() }
    }
}

/// 兼容既有对外接口的 H264Surface 外壳（底层全部接入 CarPlayDecodedFrameHub + 未压缩 CVPixelBuffer 渲染，不再冻屏）
final class H264Surface: UIView {
    private let pixelView = CarPlayPixelPreviewView(frame: .zero)

    var pictureInPictureLayer: AVSampleBufferDisplayLayer {
        pixelView.layer as! AVSampleBufferDisplayLayer
    }

    var isReadyForPictureInPicture: Bool {
        CarPlayDecodedFrameHub.shared.latestFrameSnapshot() != nil && window != nil && !isHidden && !bounds.isEmpty
    }

    var onLog: ((String) -> Void)? {
        didSet { CarPlayDecodedFrameHub.shared.onLog = onLog }
    }
    var onDisplayState: ((Bool) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)? {
        didSet { pixelView.onTouches = onTouches }
    }
    var onKeyframeNeeded: ((String) -> Void)? {
        didSet { CarPlayDecodedFrameHub.shared.onKeyframeNeeded = onKeyframeNeeded }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        pixelView.frame = bounds
        pixelView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(pixelView)
        CarPlayDecodedFrameHub.shared.onFirstFrameReady = { [weak self] in
            self?.onDisplayState?(true)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func enqueue(accessUnit: Data, codec: VideoCodec) throws {
        CarPlayDecodedFrameHub.shared.enqueue(accessUnit: accessUnit, codec: codec)
    }

    func reset() {
        CarPlayDecodedFrameHub.shared.reset()
        pixelView.reset()
        onDisplayState?(false)
    }

    func resumeAfterBackground(skippedFrames: Bool) {
        if skippedFrames {
            onKeyframeNeeded?("回到前台请求关键帧")
        }
    }

    func suspendForExternalOutput() {
        pixelView.releaseAllTouches()
    }

    func releaseAllTouches() {
        pixelView.releaseAllTouches()
    }

    func replacePictureInPictureLayer() {
        pixelView.reset()
    }
}
