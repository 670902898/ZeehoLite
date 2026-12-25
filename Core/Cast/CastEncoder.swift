import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ReplayKit
import VideoToolbox

/// 硬件 H.264 编码器（同时服务主 App 1024×600 直推与 ReplayKit Broadcast 扩展）
final class CastEncoder {
    struct EncodedFrame {
        let data: Data
        let isKeyframe: Bool
    }

    private let queue: DispatchQueue
    private let inputGate = DispatchSemaphore(value: 1)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    private var session: VTCompressionSession?
    private var pixelPool: CVPixelBufferPool?
    private var profile: CastVideoProfile?
    private var generation: UInt64 = 0
    private var inFlight = 0
    private var lastPTS: CMTime?
    private var forceKeyframe = true
    private var waitingForIDR = true
    private var sps = Data()
    private var pps = Data()
    private var frames: [EncodedFrame] = []
    private var queuedBytes = 0

    private(set) var droppedFrames: UInt64 = 0
    private(set) var isRunning = false
    var onError: ((String) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func start(profile: CastVideoProfile) throws {
        stop()
        self.profile = profile
        let width = max(16, profile.width - (profile.width % 16))
        let height = max(16, profile.height - (profile.height % 16))

        let pixelAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferMetalCompatibilityKey: true
        ]

        var created: VTCompressionSession?
        var spec: [CFString: Any] = [:]
        if #available(iOS 17.4, *) {
            spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: pixelAttrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let vt = created else {
            throw CastError.reason("无法创建硬件 H.264 编码会话（\(status)）")
        }
        self.session = vt

        do {
            try setProp(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
            try setProp(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
            try setProp(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: profile.bitrate))
            try setProp(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: profile.bitrate / 8), NSNumber(value: 1)] as CFArray)
            try setProp(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: profile.fps))
            try setProp(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: profile.fps))
            try setProp(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 1))
            try setProp(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Baseline_AutoLevel)

            guard VTCompressionSessionPrepareToEncodeFrames(vt) == noErr else {
                throw CastError.reason("硬件编码器预热失败")
            }

            var pool: CVPixelBufferPool?
            let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &pool) == kCVReturnSuccess,
                  let validPool = pool else {
                throw CastError.reason("无法分配像素缓冲池")
            }
            self.pixelPool = validPool
            self.isRunning = true
            self.forceKeyframe = true
            self.waitingForIDR = true
        } catch {
            stop()
            throw error
        }
    }

    private func setProp(_ key: CFString, _ value: CFTypeRef) throws {
        guard let session, VTSessionSetProperty(session, key: key, value: value) == noErr else {
            throw CastError.reason("编码参数配置被拒绝")
        }
    }

    /// 提交 ReplayKit 录屏样本帧
    func submit(_ sampleBuffer: CMSampleBuffer) {
        guard inputGate.wait(timeout: .now()) == .success else { return }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.inputGate.signal() }
            autoreleasepool { self.encodeSample(sampleBuffer) }
        }
    }

    /// 提交主 App 离屏渲染的 CGImage 仪表帧（1024×600 直推）
    func submit(_ cgImage: CGImage) {
        guard inputGate.wait(timeout: .now()) == .success else { return }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.inputGate.signal() }
            autoreleasepool {
                self.encodeCIImage(CIImage(cgImage: cgImage))
            }
        }
    }

    private func encodeSample(_ sample: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sample),
              let srcBuffer = CMSampleBufferGetImageBuffer(sample) else { return }
        var ciImage = CIImage(cvPixelBuffer: srcBuffer)
        if let orient = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let cgOrient = CGImagePropertyOrientation(rawValue: orient.uint32Value) {
            ciImage = ciImage.oriented(cgOrient)
        }
        encodeCIImage(ciImage)
    }

    private func encodeCIImage(_ source: CIImage) {
        guard isRunning, let session, let profile, let pixelPool else { return }

        let nowPTS = CMClockGetTime(CMClockGetHostTimeClock())
        if let last = lastPTS {
            if CMTimeCompare(nowPTS, last) <= 0 { return }
            if CMTimeGetSeconds(CMTimeSubtract(nowPTS, last)) < (0.85 / Double(max(1, profile.fps))) { return }
        }
        guard inFlight < 2 else {
            droppedFrames &+= 1
            forceKeyframe = true
            return
        }

        var outBuf: CVPixelBuffer?
        let aux: [CFString: Any] = [kCVPixelBufferPoolAllocationThresholdKey: 4]
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pixelPool, aux as CFDictionary, &outBuf) == kCVReturnSuccess,
              let dstBuffer = outBuf else {
            droppedFrames &+= 1
            return
        }

        let targetW = CGFloat(CVPixelBufferGetWidth(dstBuffer))
        let targetH = CGFloat(CVPixelBufferGetHeight(dstBuffer))
        let extent = source.extent
        guard extent.width > 0, extent.height > 0 else { return }

        let scale = min(targetW / extent.width, targetH / extent.height)
        let scaled = source
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(
                translationX: (targetW - extent.width * scale) / 2,
                y: (targetH - extent.height * scale) / 2
            ))
        let canvas = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        let composed = scaled.composited(over: CIImage(color: .black).cropped(to: canvas))
        ciContext.render(composed, to: dstBuffer, bounds: canvas, colorSpace: CGColorSpaceCreateDeviceRGB())

        let epoch = generation
        let frameProps: CFDictionary? = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        forceKeyframe = false
        lastPTS = nowPTS
        inFlight += 1

        var infoFlags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: dstBuffer,
            presentationTimeStamp: nowPTS,
            duration: CMTime(value: 1, timescale: Int32(max(1, profile.fps))),
            frameProperties: frameProps,
            infoFlagsOut: &infoFlags
        ) { [weak self] status, flags, encodedSample in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.generation == epoch, self.isRunning else { return }
                self.inFlight = max(0, self.inFlight - 1)
                guard status == noErr else {
                    self.onError?("硬件编码输出错误（\(status)）")
                    return
                }
                guard !flags.contains(.frameDropped), let encodedSample else {
                    self.droppedFrames &+= 1
                    self.forceKeyframe = true
                    return
                }
                autoreleasepool { self.consume(encodedSample) }
            }
        }
        if status != noErr {
            inFlight = max(0, inFlight - 1)
            onError?("提交视频帧失败（\(status)）")
        }
    }

    private func consume(_ sample: CMSampleBuffer) {
        guard let desc = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample),
              CMSampleBufferDataIsReady(sample) else { return }

        var nalHeaderLen: Int32 = 4
        var count = 0
        for idx in 0..<2 {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                desc,
                parameterSetIndex: idx,
                parameterSetPointerOut: &ptr,
                parameterSetSizeOut: &size,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalHeaderLen
            ) == noErr, let ptr, size > 0 {
                let ps = CastWire.startCode + Data(bytes: ptr, count: size)
                if idx == 0 { sps = ps } else { pps = ps }
            }
        }

        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, length <= CastWire.maxFrameBytes else { return }
        var avcc = Data(count: length)
        let copyStatus = avcc.withUnsafeMutableBytes { buf in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: buf.baseAddress!)
        }
        guard copyStatus == noErr,
              let annexB = try? CastWire.avccToAnnexB(avcc, lengthBytes: Int(nalHeaderLen)) else { return }

        let (au, isIDR) = CastWire.buildAccessUnit(annexB: annexB, sps: sps, pps: pps)
        if waitingForIDR && !isIDR {
            droppedFrames &+= 1
            forceKeyframe = true
            return
        }
        if frames.count >= 4 || queuedBytes + au.count > 4 * 1024 * 1024 {
            droppedFrames &+= UInt64(frames.count)
            frames.removeAll(keepingCapacity: true)
            queuedBytes = 0
            waitingForIDR = true
            forceKeyframe = true
            if !isIDR { return }
        }
        if isIDR { waitingForIDR = false }
        frames.append(EncodedFrame(data: au, isKeyframe: isIDR))
        queuedBytes += au.count
    }

    func pollFrame() -> EncodedFrame? {
        guard !frames.isEmpty else { return nil }
        let frame = frames.removeFirst()
        queuedBytes = max(0, queuedBytes - frame.data.count)
        return frame
    }

    func requestKeyframe() {
        forceKeyframe = true
    }

    func stop() {
        generation &+= 1
        isRunning = false
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        pixelPool = nil
        profile = nil
        inFlight = 0
        lastPTS = nil
        frames.removeAll(keepingCapacity: false)
        queuedBytes = 0
        sps = Data()
        pps = Data()
        ciContext.clearCaches()
    }
}
