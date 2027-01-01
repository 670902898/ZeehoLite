import Combine
import CoreGraphics
import CoreImage
import CoreLocation
import CoreMedia
import CoreText
import CoreVideo
import Darwin
import Foundation
import ImageIO
import MapKit
import Network
import ReplayKit
import Security
import UIKit
import VideoToolbox
import ZeehoSystemShared

/// Host-side ReplayKit sender bridge for the shared ScreenCast page.
///
/// The system picker still owns the broadcast prompt. A styled host control relays the
/// user's tap to its internal button because the bare picker can render as an empty hole
/// when embedded in the Compose host.
@objc public enum ScreenCastBridgeState: Int {
    case unavailable = 0
    case idle = 1
    case starting = 2
    case active = 3
    case paused = 4
    case stopping = 5
    case stopped = 6
    case failed = 7
}

@objc public protocol ScreenCastBridgeDelegate: AnyObject {
    func screenCastBridge(_ bridge: ScreenCastBridge, didChangeState state: ScreenCastBridgeState)
}

@objc(ScreenCastBridge)
public final class ScreenCastBridge: NSObject {
    public static let shared = ScreenCastBridge()

    public weak var delegate: ScreenCastBridgeDelegate?
    public let pickerView: RPSystemBroadcastPickerView
    private var pickerViewHost: UIView?
    private var previewViewHost: ScreenCastPreviewView?

    private let stateKey = "zeehocoui.screen-cast.state.v1"
    private let commandKey = "zeehocoui.screen-cast.command.v1"
    private let logKey = "zeehocoui.screen-cast.log.v1"
    private let previewSeqKey = "zeehocoui.screen-cast.preview-seq.v1"
    private let previewFileName = "screen-cast-preview.jpg"
    private let extensionIdentifierKey = "ZeehoScreenCastExtensionBundleIdentifier"
    private let targetOverride: String?

    @objc public init(targetBundleIdentifier: String? = nil) {
        targetOverride = targetBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        // A zero-sized RPSystemBroadcastPickerView often lays out its system button
        // outside the visible area and shows as a blank hole in the Compose host.
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        picker.autoresizingMask = []
        picker.backgroundColor = .clear
        picker.isOpaque = false
        picker.tintColor = .clear
        pickerView = picker
        super.init()
        pickerView.showsMicrophoneButton = false
        pickerView.preferredExtension = resolvedTargetBundleIdentifier
        publishObservedState()
    }

    /// 动态解析实际内嵌的 ReplayKit Broadcast Upload Extension Bundle ID：
    /// 优先扫描 PlugIns/*.appex 中 NSExtensionPointIdentifier == com.apple.broadcast-services-upload 的真实 ID，
    /// 彻底解决全能签/自签修改主 App Bundle ID 后 preferredExtension 失配导致无法弹出屏幕镜像的问题。
    @objc public var resolvedTargetBundleIdentifier: String? {
        if let override = targetOverride, !override.isEmpty {
            return override
        }
        if let plugInsURL = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(at: plugInsURL, includingPropertiesForKeys: nil) {
            for url in items where url.pathExtension == "appex" {
                guard let extBundle = Bundle(url: url),
                      let extDict = extBundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
                      let point = extDict["NSExtensionPointIdentifier"] as? String,
                      point == "com.apple.broadcast-services-upload",
                      let bid = extBundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !bid.isEmpty else { continue }
                return bid
            }
        }
        if let hostBid = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hostBid.isEmpty {
            return hostBid + ".broadcast"
        }
        let value = Bundle.main.object(forInfoDictionaryKey: extensionIdentifierKey) as? String
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 停止主 App 自身可能占用的 10922/10711/10710/10921/10920 端口，避免 BroadcastUpload 扩展启动时端口冲突失败。
    public func releaseHostPxcPortsIfNeeded() {
        if OffscreenNavigationCastEngine.shared.isRunning {
            _ = OffscreenNavigationCastEngine.shared.stop()
        }
        if ZeehoCarPlayInstrumentBridge.shared.isRunning {
            ZeehoCarPlayInstrumentBridge.shared.stop()
        }
    }

    /// 读取 BroadcastUpload 扩展写入共享 App Group 的实时诊断日志。
    public func recentBroadcastLogs() -> [String] {
        guard let defaults = sharedDefaults,
              let text = defaults.string(forKey: logKey),
              let rows = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else {
            return []
        }
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return rows.suffix(20).compactMap { row in
            guard let event = row["event"] as? String else { return nil }
            let ms = (row["at"] as? NSNumber)?.doubleValue ?? 0
            let stamp = ms > 0 ? df.string(from: Date(timeIntervalSince1970: ms / 1000.0)) : "--:--:--"
            if let count = (row["count"] as? NSNumber)?.intValue {
                return "[\(stamp)] \(event) (\(count))"
            }
            return "[\(stamp)] \(event)"
        }
    }

    @objc public var targetAvailable: Bool {
        guard resolvedTargetBundleIdentifier != nil else { return false }
        return AppGroup.resolve().available
    }

    /// Embed this view in the Compose/UIKit host. The styled control presents ReplayKit's
    /// system prompt through the internal system button when the user taps it.
    @objc public func makePickerView() -> UIView {
        if let host = pickerViewHost { return host }
        let host = ScreenCastPickerControl(picker: pickerView)
        pickerViewHost = host
        return host
    }

    /// Live preview view reading the latest throttled JPEG frame written by BroadcastUpload.
    @objc public func makePreviewView() -> UIView {
        if let host = previewViewHost { return host }
        let host = ScreenCastPreviewView(bridge: self)
        previewViewHost = host
        return host
    }

    @objc public func hasPreviewFrame() -> Bool {
        let current = status()
        guard current == .active || current == .paused else { return false }
        guard let url = previewFileURL(), FileManager.default.fileExists(atPath: url.path) else { return false }
        return (sharedDefaults?.object(forKey: previewSeqKey) as? NSNumber)?.int64Value ?? 0 > 0
    }

    fileprivate func previewFileURL() -> URL? {
        let resolution = AppGroup.resolve()
        guard resolution.available,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: resolution.identifier) else { return nil }
        return container.appendingPathComponent(previewFileName)
    }

    fileprivate func previewSequence() -> Int64 {
        (sharedDefaults?.object(forKey: previewSeqKey) as? NSNumber)?.int64Value ?? 0
    }

    /// Prepare the picker for the user gesture. This method deliberately does not tap it.
    @objc public func start() -> Bool {
        guard targetAvailable else {
            publish(.unavailable)
            return false
        }
        pickerView.preferredExtension = resolvedTargetBundleIdentifier
        publish(.starting)
        return true
    }

    /// Request the sender to stop through the App Group mailbox; the extension owns the stream.
    @objc public func stop() -> Bool {
        guard let defaults = sharedDefaults else {
            publish(.unavailable)
            return false
        }
        let command: [String: Any] = ["action": "stop", "createdAt": Date().timeIntervalSince1970]
        guard let data = try? JSONSerialization.data(withJSONObject: command) else { return false }
        defaults.set(data, forKey: commandKey)
        defaults.synchronize()
        publish(.stopping)
        return true
    }

    /// Read the extension-owned state from the dynamically resolved App Group.
    @objc public func status() -> ScreenCastBridgeState {
        guard targetAvailable else { return .unavailable }
        guard let raw = sharedDefaults?.string(forKey: stateKey),
              let value = State(rawValue: raw) else { return .idle }
        return value.bridgeState
    }

    @objc public func refreshStatus() { publishObservedState() }

    private enum State: String {
        case idle, starting, active, paused, stopping, stopped, failed
        var bridgeState: ScreenCastBridgeState {
            switch self {
            case .idle: return .idle
            case .starting: return .starting
            case .active: return .active
            case .paused: return .paused
            case .stopping: return .stopping
            case .stopped: return .stopped
            case .failed: return .failed
            }
        }
    }

    private var sharedDefaults: UserDefaults? {
        let resolution = AppGroup.resolve()
        guard resolution.available else { return nil }
        return UserDefaults(suiteName: resolution.identifier)
    }

    private func publishObservedState() {
        publish(status())
    }

    private func publish(_ state: ScreenCastBridgeState) {
        delegate?.screenCastBridge(self, didChangeState: state)
        NotificationCenter.default.post(name: .screenCastBridgeStateDidChange, object: self, userInfo: ["state": state.rawValue])
    }
}

public extension Notification.Name {
    static let screenCastBridgeStateDidChange = Notification.Name("ZeehoScreenCastBridgeStateDidChange")
}

/// Swift adapter exposed to Kotlin/Compose; the ReplayKit picker remains system-owned,
/// while offscreen navigation cast renders MapKit + HUD frames directly over CastWire TCP.
final class NativeScreenCastDelegate: IosScreenCastDelegate {
    static let shared = NativeScreenCastDelegate()
    private let bridge = ScreenCastBridge.shared
    private let navEngine = OffscreenNavigationCastEngine.shared

    override var pickerView: UIView { bridge.makePickerView() }
    override var previewView: UIView { bridge.makePreviewView() }
    override var targetAvailable: Bool { bridge.targetAvailable }
    override func start() -> Bool { bridge.start() }
    override func stop() -> Bool { bridge.stop() }
    override func status() -> Int32 { Int32(bridge.status().rawValue) }
    override func hasPreviewFrame() -> Bool { bridge.hasPreviewFrame() }

    override var navigationPreviewView: UIView { navEngine.previewView }
    override func startNavigationCast(argsJson: String) -> Bool { navEngine.start(argsJson: argsJson) }
    override func updateNavigationHud(argsJson: String) { navEngine.updateHud(argsJson: argsJson) }
    override func stopNavigationCast() -> Bool { navEngine.stop() }
    override func isNavigationCastRunning() -> Bool { navEngine.isRunning }
    override func isNavigationVehicleConnected() -> Bool { navEngine.isVehicleConnected }
    override func navigationSpeedKph() -> Double { navEngine.currentSpeedKph }
    override func navigationLogs() -> [String] { navEngine.recentLogs() }
}


/// 直接由系统 RPSystemBroadcastPickerView 承接用户真实点击的投屏按钮容器：
/// 底层渲染美观的胶囊视觉（不拦截事件），顶层铺满真实 RPSystemBroadcastPickerView（alpha = 0.02），
/// 彻底避免 iOS 26/27 拦截程序化 sendActions(for: .touchUpInside) 导致点不动系统录屏弹窗。
private final class ScreenCastPickerControl: UIView {
    private let picker: RPSystemBroadcastPickerView
    private let backdrop = UIView()
    private let stack = UIStackView()
    private let icon = UIImageView(image: UIImage(systemName: "record.circle.fill"))
    private let label = UILabel()

    init(picker: RPSystemBroadcastPickerView) {
        self.picker = picker
        super.init(frame: .zero)
        backgroundColor = .clear
        clipsToBounds = true
        isUserInteractionEnabled = true

        backdrop.backgroundColor = .systemBlue
        backdrop.layer.cornerRadius = 14
        backdrop.layer.cornerCurve = .continuous
        backdrop.isUserInteractionEnabled = false
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdrop)
        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        icon.tintColor = .white
        icon.contentMode = .scaleAspectFit
        icon.isUserInteractionEnabled = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 22),
            icon.heightAnchor.constraint(equalToConstant: 22),
        ])
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 1
        label.isUserInteractionEnabled = false
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let title = chinese ? "开始镜像投屏" : "Start Mirror Cast"
        label.text = title

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.isUserInteractionEnabled = false
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(label)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])

        // 顶层真实系统选择器：保持可交互并铺满整个按钮区域，点击时由系统直接唤起 ReplayKit 广播表单
        picker.removeFromSuperview()
        picker.alpha = 0.02
        picker.isUserInteractionEnabled = true
        picker.showsMicrophoneButton = false
        picker.preferredExtension = ScreenCastBridge.shared.resolvedTargetBundleIdentifier
        addSubview(picker)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        picker.frame = bounds
        picker.preferredExtension = ScreenCastBridge.shared.resolvedTargetBundleIdentifier
        Self.expandSystemButtons(in: picker, to: picker.bounds)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard bounds.contains(point) else { return nil }
        // 每次用户准备触发屏幕镜像时，顺手释放主 App 自身占用的 PXC 端口，确保 BroadcastUpload 能顺利绑定 10922/10711/10710
        ScreenCastBridge.shared.releaseHostPxcPortsIfNeeded()
        picker.preferredExtension = ScreenCastBridge.shared.resolvedTargetBundleIdentifier
        Self.expandSystemButtons(in: picker, to: picker.bounds)
        if let button = Self.systemControl(in: picker) {
            return button
        }
        return picker
    }

    private static func expandSystemButtons(in view: UIView, to rect: CGRect) {
        for child in view.subviews {
            child.frame = rect
            if let button = child as? UIButton {
                button.setImage(nil, for: .normal)
                button.imageView?.isHidden = true
                button.contentHorizontalAlignment = .fill
                button.contentVerticalAlignment = .fill
            }
            expandSystemButtons(in: child, to: child.bounds)
        }
    }

    private static func systemControl(in view: UIView) -> UIControl? {
        if let button = view as? UIButton { return button }
        for child in view.subviews {
            if let found = systemControl(in: child) { return found }
        }
        return nil
    }
}

/// Native preview surface that displays the throttled ReplayKit JPEG frames from the App Group.
private final class ScreenCastPreviewView: UIView {
    private weak var bridge: ScreenCastBridge?
    private let imageView = UIImageView()
    private var timer: Timer?
    private var lastSeq: Int64 = -1

    init(bridge: ScreenCastBridge) {
        self.bridge = bridge
        super.init(frame: .zero)
        backgroundColor = .clear
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            startPolling()
            refreshFrame()
        } else {
            stopPolling()
        }
    }

    private func startPolling() {
        guard timer == nil else { return }
        let next = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.refreshFrame()
        }
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    private func refreshFrame() {
        guard let bridge else { return }
        let state = bridge.status()
        guard state == .active || state == .paused else {
            if imageView.image != nil { imageView.image = nil }
            lastSeq = -1
            return
        }
        let seq = bridge.previewSequence()
        guard seq > 0 else { return }
        if seq == lastSeq && imageView.image != nil { return }
        guard let url = bridge.previewFileURL(), let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return }
        lastSeq = seq
        imageView.image = image
    }

    deinit {
        stopPolling()
    }
}

// MARK: - iOS 离屏地图导航推流引擎（亮屏 MKMapSnapshotter + 锁屏纯 CPU Z-Link OLED 矢量图 + 音频/定位双保活 + VideoToolbox 自愈 + CastWire TCP）

private final class OffscreenNavigationCastEngine: NSObject, CLLocationManagerDelegate {
    static let shared = OffscreenNavigationCastEngine()

    private var _previewView: UIImageView?
    var previewView: UIImageView {
        if let existing = _previewView { return existing }
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.backgroundColor = .black
        view.clipsToBounds = true
        stateLock.lock()
        let initialImage = _latestPreviewImage
        stateLock.unlock()
        view.image = initialImage
        _previewView = view
        return view
    }

    private let queue = DispatchQueue(label: "io.github.Tam.zeehocoui.navcast", qos: .userInitiated)
    private let stateLock = NSLock()
    private let phoneUUID = UUID().uuidString

    // 导航参数状态（在 queue 内读写；中国大陆 Apple MapKit 底图与叠加层统一使用 GCJ-02 坐标）
    private var maxWidth = 1024
    private var maxHeight = 600
    private var canvasWidth = 1024
    private var canvasHeight = 600
    private var announcedDisplayWidth = 0
    private var announcedDisplayHeight = 0
    private var dark = true
    private var perspective3D = true
    private var cruise = false
    private var overview = false
    private var renderStyle = "auto" // "auto" = 亮屏原生地图+锁屏自动切全屏 3D 透视街图; "vector" = 全天候 3D 透视街图（纯 CPU）
    private var groundScratch: [UInt8] = []
    private var mapEngine = "apple"  // "amap" = 亮屏抓取高德原生 3D 实时路况帧; "apple" = Apple MKMapSnapshotter
    private var headingMode = "Route"
    private var routeBearing: Double = 0
    private var phoneHeading: Double? = nil
    private var currentHeading: Double = 0
    private var originGcj: CLLocationCoordinate2D? = nil
    private var destinationGcj: CLLocationCoordinate2D? = nil
    private var routeGcj: [CLLocationCoordinate2D] = []
    private var guidanceAction = "STRAIGHT"
    private var turnSymbol = "arrow.up"
    private var guidanceDistance = ""
    private var guidanceTitle = "沿路线行驶"
    private var roadName = ""
    private var remainingText = ""
    private var tripTitle = "导航中"
    private var tripDetail = ""
    private var vehicleName = "AE3 Pro"
    private var socText = "--%"
    private var rangeText = "-- km"
    private var voltageText = ""
    private var powerText = ""
    private var speedUnit = "km/h"
    private var speedOverrideText: String? = nil

    // 地图快照与渲染缓存（mainSnapshotter 仅允许在主线程创建/启动/取消）
    private var mainSnapshotter: MKMapSnapshotter?
    private var snapshotRequestId: Int64 = 0
    private var lastSnapshot: MKMapSnapshotter.Snapshot?
    private var lastAmapImage: UIImage?
    private var lastAmapCapturedAt: CFAbsoluteTime = 0
    private var lastSnapshotOrigin: CLLocationCoordinate2D?
    private var lastSnapshotHeading: Double = 0
    private var lastSnapshotAt: CFAbsoluteTime = 0
    private var lastTilePrefetchAt: CFAbsoluteTime = 0
    private var lastPumpKeepaliveAt: CFAbsoluteTime = 0
    private var maxQueueDepth: Int = 12
    private var lastPixelBuffer: CVPixelBuffer?
    private var pixelPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var framePumpTimer: DispatchSourceTimer?
    private var lastClockText = ""
    private var frameDirty = true
    private var lastEncoderRebuildAt: CFAbsoluteTime = 0
    private lazy var cpuMapTiles: OffscreenCpuMapTileStore = {
        let store = OffscreenCpuMapTileStore()
        store.onTileReady = { [weak self] in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.frameDirty = true
                self.drawAndPushFrameLocked(forceKeyFrame: false)
            }
        }
        return store
    }()

    // CastWire / 极核 PXC TCP 服务端（10922/10711/10710 + 10921/10920 + 10930 主动探针）与 H.264 编码器
    private var listeners: [NWListener] = []
    private var connections: [NWConnection] = []
    private var controlConnection: NWConnection?
    private var mediaConnection: NWConnection?
    private var keepaliveTimers: [ObjectIdentifier: DispatchSourceTimer] = [:]
    private var nextKeepaliveCode: Int32 = 10
    private var pullIdleTimer: DispatchSourceTimer?
    private var announcementTimer: DispatchSourceTimer?
    private var reverseStarted = false
    private var isIosMediaMode = false
    private var config: CastWire.CaptureConfig?
    private var encoder: VTCompressionSession?
    private var rsaPrivateKey: SecKey?
    private var rsaPublicKeySPKI: Data?
    private var pendingDataConnection: NWConnection?
    private var pendingDataPulls = 0
    /// 4 帧超低延迟且严格 IDR 门控的 FIFO 帧队列 + AUD NAL 边界
    private var frameQueue: [(data: Data, isKey: Bool)] = []
    private var waitingForIDR = true
    private var forceNextKeyFrame = true
    private var lastKeyframe: Data?
    private var loggedFirstFrame = false
    private var sentFirstFrame = false
    private static let audNAL = Data([0, 0, 0, 1, 9, 0x10])
    private var frameIndex: Int32 = 0
    private var mediaStarted = false

    // 主线程后台保活（静音音频会话 + 后台持续定位 + 锁屏前后台生命周期监听）
    private var locationManager: CLLocationManager?
    private let backgroundKeepAlive = BackgroundKeepAlive()
    private var lifecycleObservers: [NSObjectProtocol] = []

    // 跨线程可读状态（由 stateLock 保护）
    private var _running = false
    private var _vehicleConnected = false
    private var _speedKph: Double = -1.0
    private var _isAppInBackground = false
    private var _logs: [String] = []
    private var _latestPreviewImage: UIImage? = nil

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _running
    }

    var isVehicleConnected: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _vehicleConnected
    }

    var currentSpeedKph: Double {
        stateLock.lock(); defer { stateLock.unlock() }
        return _speedKph
    }

    private var isAppInBackground: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _isAppInBackground
    }

    func recentLogs() -> [String] {
        stateLock.lock(); defer { stateLock.unlock() }
        return _logs
    }

    private func appendLog(_ message: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let stamped = "[\(df.string(from: Date()))] \(message)"
        stateLock.lock()
        _logs.append(stamped)
        if _logs.count > 40 { _logs.removeFirst(_logs.count - 40) }
        stateLock.unlock()
    }

    func start(argsJson: String) -> Bool {
        guard let data = argsJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            appendLog("导航参数解析失败")
            return false
        }
        // 启动离屏导航推流前释放 CarPlay 仪表桥接端口，避免 10922/10711/10710 冲突
        ZeehoCarPlayInstrumentBridge.shared.stop()

        var ok = false
        queue.sync {
            self.stopLocked()
            self.applyStartArgsLocked(obj)
            guard self.originGcj != nil else {
                self.appendLog("缺少定位起点，无法启动离屏导航")
                ok = false
                return
            }
            self.startListenersLocked()
            self.startAnnouncementProbeLocked()
            self.stateLock.lock()
            self._running = true
            self.stateLock.unlock()
            self.appendLog("离屏地图推流已启动 (\(self.canvasWidth)x\(self.canvasHeight) · \(self.renderStyle == "vector" ? "全天候高清街图" : "智能双模"))")
            ok = true
        }
        if ok {
            // 严禁在主线程 queue.sync 内渲染或创建 MKMapSnapshotter（防止死锁与主线程阻塞）；异步拉起首帧与保活
            DispatchQueue.main.async { [weak self] in
                self?.startMainThreadServices()
            }
            queue.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.ensureSessionKeyPair()
                self.prefetchRouteTilesLocked(force: true)
                self.drawAndPushFrameLocked(forceKeyFrame: true)
                if !self.isAppInBackground && self.renderStyle != "vector" {
                    self.requestMapSnapshotLocked(force: true)
                }
                self.startFramePumpLocked()
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stopMainThreadServices()
            }
        }
        return ok
    }

    func updateHud(argsJson: String) {
        guard let data = argsJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        queue.async {
            guard self.isRunning else { return }
            let prevOverview = self.overview
            let prevMode = self.headingMode
            let prevStyle = self.renderStyle
            let prevDark = self.dark
            var routeUpdated = false

            if let mode = Self.nonEmptyString(obj["headingMode"]) { self.headingMode = mode }
            if let style = Self.nonEmptyString(obj["renderStyle"]) { self.renderStyle = style }
            if let eng = Self.nonEmptyString(obj["mapEngine"]) { self.mapEngine = eng }
            if let d = obj["dark"] as? Bool { self.dark = d }
            if let p3d = obj["perspective3D"] as? Bool { self.perspective3D = p3d }
            if let c = obj["cruise"] as? Bool { self.cruise = c }
            if let hd = (obj["phoneHeading"] as? NSNumber)?.doubleValue, hd.isFinite { self.phoneHeading = hd }
            if let brg = (obj["heading"] as? NSNumber)?.doubleValue, brg.isFinite { self.routeBearing = brg }
            if let ov = obj["overview"] as? Bool { self.overview = ov }
            if let sp = obj["speedText"] as? String {
                self.speedOverrideText = sp.isEmpty ? nil : sp
            }
            if let action = Self.nonEmptyString(obj["action"]) { self.guidanceAction = action }
            if let sym = Self.nonEmptyString(obj["turnSymbol"]) { self.turnSymbol = sym }
            if let gd = obj["guidanceDistance"] as? String { self.guidanceDistance = gd }
            if let gt = obj["guidanceTitle"] as? String, !gt.isEmpty { self.guidanceTitle = gt }
            if let rn = obj["roadName"] as? String { self.roadName = rn }
            if let rem = obj["remainingText"] as? String { self.remainingText = rem }
            if let tt = obj["tripTitle"] as? String, !tt.isEmpty { self.tripTitle = tt }
            if let td = obj["tripDetail"] as? String { self.tripDetail = td }
            if let vn = Self.nonEmptyString(obj["vehicleName"]) { self.vehicleName = vn }
            if let soc = Self.nonEmptyString(obj["socText"]) { self.socText = soc }
            if let rng = Self.nonEmptyString(obj["rangeText"]) { self.rangeText = rng }
            if let vt = obj["voltageText"] as? String { self.voltageText = vt }
            if let pt = obj["powerText"] as? String { self.powerText = pt }

            if let orig = obj["origin"] as? [String: Any], let c = Self.parseGcjCoord(orig) {
                self.originGcj = c
            }
            if let dest = obj["destination"] as? [String: Any], let c = Self.parseGcjCoord(dest) {
                self.destinationGcj = c
                routeUpdated = true
            } else if obj["clearDestination"] as? Bool == true {
                self.destinationGcj = nil
                self.routeGcj = []
                routeUpdated = true
            }
            if let arr = obj["route"] as? [[String: Any]] {
                self.routeGcj = arr.compactMap { Self.parseGcjCoord($0) }
                routeUpdated = true
            }

            self.currentHeading = self.desiredBearingLocked()
            self.frameDirty = true
            if routeUpdated || prevDark != self.dark {
                self.prefetchRouteTilesLocked(force: true)
            }

            let needsSnapshot = !self.isAppInBackground && self.renderStyle != "vector"
            if needsSnapshot {
                if prevOverview != self.overview || prevMode != self.headingMode || prevStyle != self.renderStyle || prevDark != self.dark || routeUpdated {
                    self.requestMapSnapshotLocked(force: true)
                } else {
                    let desired = self.desiredBearingLocked()
                    let delta = abs(((desired - self.lastSnapshotHeading) + 540.0).truncatingRemainder(dividingBy: 360.0) - 180.0)
                    let moved: Double = {
                        guard let prev = self.lastSnapshotOrigin, let cur = self.originGcj else { return 999.0 }
                        return CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                            .distance(from: CLLocation(latitude: cur.latitude, longitude: cur.longitude))
                    }()
                    if delta >= 8.0 || moved >= 12.0 {
                        self.requestMapSnapshotLocked(force: false)
                    }
                }
            } else if self.renderStyle == "vector" {
                self.cancelMapSnapshotLocked()
            }
            self.drawAndPushFrameLocked(forceKeyFrame: false)
        }
    }

    func stop() -> Bool {
        DispatchQueue.main.async { [weak self] in
            self?.stopMainThreadServices()
            self?.mainSnapshotter?.cancel()
            self?.mainSnapshotter = nil
            self?._previewView?.image = nil
        }
        queue.sync {
            self.stopLocked()
            self.appendLog("离屏地图推流已停止")
        }
        return true
    }

    // MARK: - 主线程生命周期、音频保活与后台导航定位

    private func startMainThreadServices() {
        stopMainThreadServices()

        let inBg = UIApplication.shared.applicationState == .background
        stateLock.lock()
        _isAppInBackground = inBg
        stateLock.unlock()

        // 1) 启动静音音频后台保活（与语音播报 .mixWithOthers 共存），杜绝锁屏 10 秒被 iOS 挂起杀 TCP！
        backgroundKeepAlive.onLog = { [weak self] msg in
            self?.appendLog(msg)
        }
        _ = backgroundKeepAlive.start()

        // 2) 监听锁屏/前后台切换：进入后台瞬间自动切换纯 CPU 矢量渲染（避开后台 Metal GPU 禁止）
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.handleAppBackgroundTransition(inBackground: true, reason: "进入后台/锁屏")
            },
            center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
                self?.handleAppBackgroundTransition(inBackground: true, reason: "屏幕已锁定")
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.handleAppBackgroundTransition(inBackground: false, reason: "返回前台")
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.handleAppBackgroundTransition(inBackground: false, reason: "亮屏活跃")
            },
        ]

        // 3) 启动导航级后台定位（蓝条指示器 + automotiveNavigation + 不自动暂停）
        startLocationUpdatesOnMain()
    }

    private func stopMainThreadServices() {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        lifecycleObservers.removeAll()
        stopLocationUpdatesOnMain()
        backgroundKeepAlive.stop()
    }

    private func handleAppBackgroundTransition(inBackground: Bool, reason: String) {
        stateLock.lock()
        let changed = (_isAppInBackground != inBackground)
        _isAppInBackground = inBackground
        stateLock.unlock()
        guard changed else { return }

        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            if inBackground {
                self.cancelMapSnapshotLocked()
                self.appendLog("\(reason)：自动切换纯 CPU 真实路网瓦片持续渲染")
                self.frameDirty = true
                self.drawAndPushFrameLocked(forceKeyFrame: true)
            } else {
                self.appendLog("\(reason)：恢复前台渲染")
                self.frameDirty = true
                if self.renderStyle != "vector" {
                    self.requestMapSnapshotLocked(force: true)
                }
                self.drawAndPushFrameLocked(forceKeyFrame: true)
            }
        }
    }

    // MARK: - 参数解析与坐标转换

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String, !str.isEmpty else { return nil }
        return str
    }

    private func applyStartArgsLocked(_ obj: [String: Any]) {
        maxWidth = max(320, min(3840, (obj["width"] as? NSNumber)?.intValue ?? 1024))
        maxHeight = max(240, min(2160, (obj["height"] as? NSNumber)?.intValue ?? 600))
        canvasWidth = (maxWidth / 2) * 2
        canvasHeight = (maxHeight / 2) * 2
        dark = (obj["dark"] as? Bool) ?? ((obj["dark"] as? String) != "false")
        perspective3D = (obj["perspective3D"] as? Bool) ?? true
        cruise = (obj["cruise"] as? Bool) ?? ((obj["cruise"] as? String) == "true")
        overview = (obj["overview"] as? Bool) ?? false
        renderStyle = Self.nonEmptyString(obj["renderStyle"]) ?? "auto"
        mapEngine = Self.nonEmptyString(obj["mapEngine"]) ?? "apple"
        headingMode = Self.nonEmptyString(obj["headingMode"]) ?? "Route"
        routeBearing = (obj["heading"] as? NSNumber)?.doubleValue ?? 0.0
        guidanceAction = Self.nonEmptyString(obj["action"]) ?? "STRAIGHT"
        turnSymbol = Self.nonEmptyString(obj["turnSymbol"]) ?? Self.symbolName(forAction: guidanceAction)
        guidanceDistance = (obj["guidanceDistance"] as? String) ?? ""
        guidanceTitle = Self.nonEmptyString(obj["guidanceTitle"]) ?? (cruise ? "自由巡航" : "沿路线行驶")
        roadName = (obj["roadName"] as? String) ?? ""
        remainingText = (obj["remainingText"] as? String) ?? ""
        tripTitle = Self.nonEmptyString(obj["tripTitle"]) ?? (cruise ? "巡航模式" : "导航中")
        tripDetail = (obj["tripDetail"] as? String) ?? ""
        vehicleName = Self.nonEmptyString(obj["vehicleName"]) ?? "AE3 Pro"
        socText = Self.nonEmptyString(obj["socText"]) ?? "--%"
        rangeText = Self.nonEmptyString(obj["rangeText"]) ?? "-- km"
        voltageText = (obj["voltageText"] as? String) ?? ""
        powerText = (obj["powerText"] as? String) ?? ""
        speedUnit = Self.nonEmptyString(obj["speedUnit"]) ?? "km/h"
        speedOverrideText = Self.nonEmptyString(obj["speedText"])

        if let orig = obj["origin"] as? [String: Any], let c = Self.parseGcjCoord(orig) {
            originGcj = c
        } else {
            originGcj = nil
        }
        if let dest = obj["destination"] as? [String: Any], let c = Self.parseGcjCoord(dest) {
            destinationGcj = c
        } else {
            destinationGcj = nil
        }
        if let arr = obj["route"] as? [[String: Any]] {
            routeGcj = arr.compactMap { Self.parseGcjCoord($0) }
        } else {
            routeGcj = []
        }
        currentHeading = desiredBearingLocked()
        frameDirty = true
    }

    private func desiredBearingLocked() -> Double {
        if overview || headingMode == "North" { return 0.0 }
        if headingMode == "Phone", let hd = phoneHeading { return hd }
        return routeBearing
    }

    private static func symbolName(forAction action: String) -> String {
        let upper = action.uppercased()
        if upper.contains("SLIGHT_LEFT") || upper.contains("左前") { return "arrow.up.left" }
        if upper.contains("SLIGHT_RIGHT") || upper.contains("右前") { return "arrow.up.right" }
        if upper.contains("LEFT") || upper.contains("左转") { return "arrow.turn.up.left" }
        if upper.contains("RIGHT") || upper.contains("右转") { return "arrow.turn.up.right" }
        if upper.contains("UTURN") || upper.contains("TURN") || upper.contains("掉头") { return "arrow.uturn.down" }
        if upper.contains("ARRIVE") || upper.contains("到达") { return "flag.checkered" }
        return "arrow.up"
    }

    private static func parseGcjCoord(_ dict: [String: Any]) -> CLLocationCoordinate2D? {
        guard let lat = (dict["lat"] as? NSNumber)?.doubleValue,
              let lon = (dict["lon"] as? NSNumber)?.doubleValue,
              lat.isFinite, lon.isFinite,
              lat >= -85.05112878, lat <= 85.05112878,
              lon >= -180.0, lon <= 180.0,
              !(lat == 0 && lon == 0) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// CoreLocation 返回硬件 WGS-84 坐标，在中国大陆需转为 GCJ-02 才能与 Apple MapKit / 高德路线对齐。
    private static func wgs84ToGcj02(lat wgsLat: Double, lon wgsLon: Double) -> CLLocationCoordinate2D {
        if wgsLon < 72.004 || wgsLon > 137.8347 || wgsLat < 0.8293 || wgsLat > 55.8271 {
            return CLLocationCoordinate2D(latitude: wgsLat, longitude: wgsLon)
        }
        let a = 6378245.0
        let ee = 0.00669342162296594323
        func tLat(_ x: Double, _ y: Double) -> Double {
            var r = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
            r += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
            r += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
            r += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
            return r
        }
        func tLon(_ x: Double, _ y: Double) -> Double {
            var r = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
            r += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
            r += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
            r += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
            return r
        }
        let radLat = wgsLat / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        let dLat = (tLat(wgsLon - 105.0, wgsLat - 35.0) * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * .pi)
        let dLon = (tLon(wgsLon - 105.0, wgsLat - 35.0) * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return CLLocationCoordinate2D(latitude: wgsLat + dLat, longitude: wgsLon + dLon)
    }

    // MARK: - 主线程实时定位（GPS 车速与锁屏后台位置跟踪）

    private func startLocationUpdatesOnMain() {
        stopLocationUpdatesOnMain()
        let mgr = CLLocationManager()
        mgr.delegate = self
        mgr.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        mgr.activityType = .automotiveNavigation
        mgr.distanceFilter = 3
        let hasBgLocation = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true
        mgr.allowsBackgroundLocationUpdates = hasBgLocation
        mgr.showsBackgroundLocationIndicator = hasBgLocation
        mgr.pausesLocationUpdatesAutomatically = false
        let auth = mgr.authorizationStatus
        if auth == .notDetermined {
            mgr.requestWhenInUseAuthorization()
        } else if auth == .authorizedWhenInUse || auth == .authorizedAlways {
            mgr.startUpdatingLocation()
            if CLLocationManager.headingAvailable() { mgr.startUpdatingHeading() }
        }
        locationManager = mgr
    }

    private func stopLocationUpdatesOnMain() {
        locationManager?.stopUpdatingLocation()
        locationManager?.stopUpdatingHeading()
        locationManager?.delegate = nil
        locationManager = nil
        stateLock.lock()
        _speedKph = -1.0
        stateLock.unlock()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let auth = manager.authorizationStatus
        if auth == .authorizedWhenInUse || auth == .authorizedAlways {
            manager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 120 else { return }
        let speedKph = loc.speed >= 0 ? loc.speed * 3.6 : -1.0
        stateLock.lock()
        _speedKph = speedKph
        stateLock.unlock()
        let coord = Self.wgs84ToGcj02(lat: loc.coordinate.latitude, lon: loc.coordinate.longitude)
        let course = loc.course >= 0 ? loc.course : nil
        queue.async {
            guard self.isRunning else { return }
            self.originGcj = coord
            if let course, speedKph >= 3.5 {
                self.routeBearing = course
            }
            self.currentHeading = self.desiredBearingLocked()
            self.frameDirty = true
            self.prefetchRouteTilesLocked(force: false)

            if !self.isAppInBackground && self.renderStyle != "vector" {
                let moved: Double
                if let prev = self.lastSnapshotOrigin {
                    moved = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                        .distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
                } else {
                    moved = 999.0
                }
                if moved >= 12.0 {
                    self.requestMapSnapshotLocked(force: false)
                }
            }
            self.drawAndPushFrameLocked(forceKeyFrame: false)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let raw = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        guard raw.isFinite, raw >= 0 else { return }
        queue.async {
            guard self.isRunning else { return }
            self.phoneHeading = raw
            if self.headingMode == "Phone" && !self.overview {
                self.currentHeading = raw
                self.frameDirty = true
                let delta = abs(((raw - self.lastSnapshotHeading) + 540.0).truncatingRemainder(dividingBy: 360.0) - 180.0)
                if !self.isAppInBackground && self.renderStyle != "vector" {
                    if delta >= 10.0 {
                        self.requestMapSnapshotLocked(force: false)
                    }
                } else if delta >= 5.0 {
                    self.drawAndPushFrameLocked(forceKeyFrame: false)
                }
            }
        }
    }

    // MARK: - MKMapSnapshotter 离屏地图渲染（严格主线程创建/启动/取消，仅前台启用）+ 纯 CPU CoreGraphics/CoreText 矢量渲染（锁屏无缝接管）

    private func cancelMapSnapshotLocked() {
        snapshotRequestId &+= 1
        DispatchQueue.main.async { [weak self] in
            self?.mainSnapshotter?.cancel()
            self?.mainSnapshotter = nil
        }
    }

    private func requestMapSnapshotLocked(force: Bool) {
        guard !isAppInBackground, renderStyle != "vector" else { return }
        guard let origin = originGcj else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let minSnapGap: CFTimeInterval = (mapEngine == "amap") ? 0.25 : 0.55
        if !force && now - lastSnapshotAt < minSnapGap { return }
        lastSnapshotAt = now

        snapshotRequestId &+= 1
        let reqId = snapshotRequestId
        let w = CGFloat(max(64, canvasWidth))
        let h = CGFloat(max(64, canvasHeight))
        let heading = overview ? 0.0 : desiredBearingLocked()
        let isDark = dark
        let isCruise = cruise
        let isOverview = overview
        let routeSnap = routeGcj
        let destSnap = destinationGcj
        let currentEngine = mapEngine
        currentHeading = heading
        lastSnapshotOrigin = origin
        lastSnapshotHeading = heading

        // 方案 A（高德原生 SDK 模式）：亮屏前台优先抓取活跃 MAMapView 实时 3D 路况画面推给车机；锁屏后自动无缝切换纯 CPU 高德道路瓦片
        if currentEngine == "amap" {
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isAppInBackground else { return }
                if AmapNativeLiveMapSnapshotHub.shared.hasActiveMapView {
                    AmapNativeLiveMapSnapshotHub.shared.captureSnapshot { [weak self] image in
                        guard let self else { return }
                        self.queue.async { [weak self] in
                            guard let self, self.isRunning, self.snapshotRequestId == reqId else { return }
                            if let image {
                                self.lastAmapImage = image
                                self.lastAmapCapturedAt = CFAbsoluteTimeGetCurrent()
                            }
                            self.frameDirty = true
                            self.drawAndPushFrameLocked(forceKeyFrame: false)
                        }
                    }
                } else {
                    self.queue.async { [weak self] in
                        guard let self, self.isRunning else { return }
                        self.lastAmapImage = nil
                        self.frameDirty = true
                        self.drawAndPushFrameLocked(forceKeyFrame: false)
                    }
                }
            }
            return
        }

        // 方案 B（Apple MapKit）：必须在主线程创建/启动/取消 MKMapSnapshotter 与 UITraitCollection
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning, !self.isAppInBackground else { return }
            self.mainSnapshotter?.cancel()
            self.mainSnapshotter = nil

            let options = MKMapSnapshotter.Options()
            options.size = CGSize(width: w, height: h)
            options.scale = 1.0
            options.mapType = .standard
            options.showsBuildings = true
            options.traitCollection = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)

            if isOverview && routeSnap.count >= 2 {
                var minLat = origin.latitude
                var maxLat = origin.latitude
                var minLon = origin.longitude
                var maxLon = origin.longitude
                for p in routeSnap {
                    minLat = min(minLat, p.latitude)
                    maxLat = max(maxLat, p.latitude)
                    minLon = min(minLon, p.longitude)
                    maxLon = max(maxLon, p.longitude)
                }
                if let d = destSnap {
                    minLat = min(minLat, d.latitude)
                    maxLat = max(maxLat, d.latitude)
                    minLon = min(minLon, d.longitude)
                    maxLon = max(maxLon, d.longitude)
                }
                let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2.0, longitude: (minLon + maxLon) / 2.0)
                let span = MKCoordinateSpan(
                    latitudeDelta: min(120.0, max(0.005, (maxLat - minLat) * 1.55)),
                    longitudeDelta: min(160.0, max(0.005, (maxLon - minLon) * 1.55))
                )
                options.region = MKCoordinateRegion(center: center, span: span)
            } else {
                options.camera = MKMapCamera(
                    lookingAtCenter: origin,
                    fromDistance: isCruise ? 480 : 380,
                    pitch: 45,
                    heading: heading
                )
            }

            let snapshotter = MKMapSnapshotter(options: options)
            self.mainSnapshotter = snapshotter
            snapshotter.start(with: self.queue) { [weak self] snapshot, error in
                guard let self, self.isRunning, self.snapshotRequestId == reqId else { return }
                DispatchQueue.main.async { [weak self] in
                    if self?.mainSnapshotter === snapshotter {
                        self?.mainSnapshotter = nil
                    }
                }
                if let snapshot {
                    self.lastSnapshot = snapshot
                    self.frameDirty = true
                    self.drawAndPushFrameLocked(forceKeyFrame: false)
                } else if let error {
                    self.appendLog("原生实景地图暂不可用，自动切换全屏高清街图: \(error.localizedDescription)")
                    self.frameDirty = true
                    self.drawAndPushFrameLocked(forceKeyFrame: false)
                }
            }
        }
    }

    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()

    private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    private func drawAndPushFrameLocked(forceKeyFrame: Bool) {
        let targetW = max(64, min(3840, ((config?.width ?? canvasWidth) / 2) * 2))
        let targetH = max(64, min(2160, ((config?.height ?? canvasHeight) / 2) * 2))
        let size = CGSize(width: targetW, height: targetH)

        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        let clockStr = df.string(from: Date())
        lastClockText = clockStr
        frameDirty = false

        let inBackground = isAppInBackground
        let snapshot = lastSnapshot
        let amapImage = lastAmapImage
        let amapFresh = (mapEngine == "amap") && (amapImage != nil) && (CFAbsoluteTimeGetCurrent() - lastAmapCapturedAt < 4.5)
        let origin = originGcj
        let destination = destinationGcj
        let route = routeGcj
        let heading = overview ? 0.0 : desiredBearingLocked()
        currentHeading = heading

        let snapshotStale: Bool = {
            if mapEngine == "amap" { return !amapFresh }
            if snapshot == nil { return true }
            if overview { return false }
            guard let prev = lastSnapshotOrigin, let cur = origin else { return true }
            let moved = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                .distance(from: CLLocation(latitude: cur.latitude, longitude: cur.longitude))
            return moved > 55.0
        }()

        // 锁屏/后台、用户选择纯黑 OLED 矢量模式、或实景快照不可用/滞后时，使用 100% 纯 CPU 高德真实路网瓦片渲染
        let useVectorMode = (renderStyle == "vector") || inBackground || snapshotStale

        let speedVal = currentSpeedKph
        let speedText: String
        if let override = speedOverrideText, !override.isEmpty {
            speedText = override
        } else if speedVal >= 0 {
            speedText = speedVal > 0 && speedVal < 1 ? "<1" : String(Int(speedVal.rounded()))
        } else {
            speedText = "--"
        }

        // 直接在 CVPixelBuffer CPU 内存中通过纯 CoreGraphics + CoreText 单次绘制，彻底杜绝后台线程调用 UIKit/TextKit/UIGraphicsImageRenderer 导致的闪退与后台 GPU 杀进程
        guard let buffer = acquirePixelBufferLocked(width: targetW, height: targetH) else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        var previewCGImage: CGImage? = nil
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let destBytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            if let cg = CGContext(
                data: base,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: destBytesPerRow,
                space: Self.rgbColorSpace,
                bitmapInfo: bitmapInfo
            ) {
                cg.setAllowsAntialiasing(true)
                cg.setShouldAntialias(true)
                // 翻转坐标系使 (0,0) 位于左上角、y 轴向下，与屏幕坐标 1:1 对齐
                cg.translateBy(x: 0, y: CGFloat(targetH))
                cg.scaleBy(x: 1.0, y: -1.0)

                if useVectorMode {
                    drawZLinkOledVectorFrame(
                        cg: cg,
                        destBase: base,
                        destBytesPerRow: destBytesPerRow,
                        targetW: targetW,
                        targetH: targetH,
                        size: size,
                        clockStr: clockStr,
                        speedText: speedText,
                        speedVal: max(0, speedVal),
                        origin: origin,
                        destination: destination,
                        route: route,
                        heading: heading,
                        inBackground: inBackground
                    )
                } else if amapFresh, let amapImage {
                    drawAmapForegroundFrame(
                        cg: cg,
                        size: size,
                        image: amapImage,
                        clockStr: clockStr,
                        speedText: speedText,
                        speedVal: max(0, speedVal)
                    )
                } else if let snapshot {
                    drawMapKitSnapshotFrame(
                        cg: cg,
                        size: size,
                        snapshot: snapshot,
                        clockStr: clockStr,
                        speedText: speedText,
                        speedVal: max(0, speedVal),
                        origin: origin,
                        destination: destination,
                        route: route,
                        heading: heading
                    )
                }

                if !inBackground {
                    previewCGImage = cg.makeImage()
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        if let previewCGImage, !inBackground {
            let previewImage = UIImage(cgImage: previewCGImage)
            stateLock.lock()
            _latestPreviewImage = previewImage
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?._previewView?.image = previewImage
            }
        }

        lastPixelBuffer = buffer
        encodePixelBufferLocked(buffer, forceKeyFrame: forceKeyFrame || lastKeyframe == nil)
    }

    // MARK: - 渲染模式 A2：前台高德原生 3D 实时路况底图 + HUD 卡片叠加（亮屏抓图，锁屏自动切换纯 CPU 瓦片）

    private func drawAmapForegroundFrame(
        cg: CGContext,
        size: CGSize,
        image: UIImage,
        clockStr: String,
        speedText: String,
        speedVal: Double
    ) {
        let rect = CGRect(origin: .zero, size: size)
        cg.setFillColor(Self.rgba(0.04, 0.07, 0.11, 1))
        cg.fill(rect)
        if let cgImg = image.cgImage {
            let iw = CGFloat(cgImg.width)
            let ih = CGFloat(cgImg.height)
            let scale = max(size.width / max(1, iw), size.height / max(1, ih))
            let drawW = iw * scale
            let drawH = ih * scale
            let drawRect = CGRect(x: (size.width - drawW) * 0.5, y: (size.height - drawH) * 0.5, width: drawW, height: drawH)
            cg.saveGState()
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: 1.0, y: -1.0)
            cg.draw(cgImg, in: drawRect)
            cg.restoreGState()
        }
        drawForegroundHudOverlay(cg: cg, size: size, clockStr: clockStr, speedText: speedText, speedVal: speedVal)
    }

    private func drawForegroundHudOverlay(cg: CGContext, size: CGSize, clockStr: String, speedText: String, speedVal: Double) {
        let isDark = dark
        let landscape = size.width >= size.height
        let scale = min(size.width / (landscape ? 760.0 : 560.0), size.height / 480.0)
        let inset = 16.0 * scale
        let corner = 24.0 * scale
        let cardW = size.width * (landscape ? 0.37 : 0.62)
        let guidanceH = 162.0 * scale
        let tripH = 110.0 * scale
        let speedD = 122.0 * scale

        let panelBg = isDark ? Self.rgba(0.04, 0.08, 0.14, 0.88) : Self.rgba(1.0, 1.0, 1.0, 0.92)
        let panelBorder = isDark ? Self.rgba(0.45, 0.85, 1.0, 0.22) : Self.rgba(0.0, 0.0, 0.0, 0.10)
        let fgColor = isDark ? Self.rgba(1, 1, 1, 1) : Self.rgba(0.05, 0.09, 0.15, 1.0)
        let mutedColor = isDark ? Self.rgba(0.72, 0.80, 0.89, 1.0) : Self.rgba(0.28, 0.35, 0.44, 1.0)
        let accentColor = isDark ? Self.rgba(0.18, 0.92, 0.72, 1.0) : Self.rgba(0.0, 0.48, 0.82, 1.0)
        let iconChipBg = isDark ? Self.rgba(0.12, 0.84, 0.64, 0.18) : Self.rgba(0.0, 0.48, 0.82, 0.12)

        // 左上角转向引导玻璃浮卡
        let guidanceRect = CGRect(x: inset, y: inset, width: cardW, height: guidanceH)
        Self.fillRoundedRect(cg: cg, rect: guidanceRect, radius: corner, fill: panelBg, stroke: panelBorder, lineWidth: max(1, 1.3 * scale))

        let chipRect = CGRect(x: guidanceRect.minX + 14 * scale, y: guidanceRect.midY - 38 * scale, width: 76 * scale, height: 76 * scale)
        Self.fillRoundedRect(cg: cg, rect: chipRect, radius: 18 * scale, fill: iconChipBg, stroke: accentColor, lineWidth: max(1, 1.1 * scale))
        let iconBox = chipRect.insetBy(dx: 8 * scale, dy: 8 * scale)
        Self.drawManeuverArrow(in: cg, rect: iconBox, action: guidanceAction, color: accentColor)

        let textX = chipRect.maxX + 14 * scale
        let textW = guidanceRect.maxX - textX - 14 * scale
        let distStr = guidanceDistance.isEmpty ? (cruise ? "自由巡航" : "前方") : guidanceDistance
        Self.drawText(cg: cg, distStr, in: CGRect(x: textX, y: guidanceRect.minY + 16 * scale, width: textW, height: 46 * scale), fontSize: max(18, 35 * scale), bold: true, color: fgColor)
        if !roadName.isEmpty {
            Self.drawText(cg: cg, roadName, in: CGRect(x: textX, y: guidanceRect.minY + 62 * scale, width: textW, height: 24 * scale), fontSize: max(12, 18 * scale), bold: true, color: accentColor)
        }
        Self.drawText(cg: cg, guidanceTitle, in: CGRect(x: textX, y: guidanceRect.minY + (roadName.isEmpty ? 72 : 88) * scale, width: textW, height: 66 * scale), fontSize: max(13, 21 * scale), bold: true, color: mutedColor, lines: 2)

        // 左下角行程、时间与车况电量浮卡
        let tripRect = CGRect(x: inset, y: size.height - inset - tripH, width: cardW, height: tripH)
        Self.fillRoundedRect(cg: cg, rect: tripRect, radius: corner, fill: panelBg, stroke: panelBorder, lineWidth: max(1, 1.3 * scale))

        let topLine = !remainingText.isEmpty ? remainingText : tripTitle
        Self.drawText(cg: cg, topLine, in: CGRect(x: tripRect.minX + 18 * scale, y: tripRect.minY + 14 * scale, width: tripRect.width - 102 * scale, height: 36 * scale), fontSize: max(15, 27 * scale), bold: true, color: fgColor)
        Self.drawText(cg: cg, clockStr, in: CGRect(x: tripRect.maxX - 86 * scale, y: tripRect.minY + 16 * scale, width: 68 * scale, height: 30 * scale), fontSize: max(13, 20 * scale), bold: true, color: mutedColor, alignment: .right)

        let vehicleLine = "\(vehicleName) · 电量 \(socText) · 续航 \(rangeText)"
        let subText = tripDetail.isEmpty ? vehicleLine : "\(tripDetail) · \(socText) · \(rangeText)"
        Self.drawText(cg: cg, subText, in: CGRect(x: tripRect.minX + 18 * scale, y: tripRect.minY + 58 * scale, width: tripRect.width - 36 * scale, height: 34 * scale), fontSize: max(12, 18 * scale), bold: false, color: mutedColor)

        // 右上角带动态速度霓虹弧的圆形车速表
        let speedRect = CGRect(x: size.width - inset - speedD, y: inset, width: speedD, height: speedD)
        let speedCenter = CGPoint(x: speedRect.midX, y: speedRect.midY)
        let arcRadius = speedD * 0.5 - 5.0 * scale
        cg.saveGState()
        cg.setFillColor(panelBg)
        cg.fillEllipse(in: speedRect)
        cg.setStrokeColor(isDark ? Self.rgba(1, 1, 1, 0.12) : Self.rgba(0, 0, 0, 0.08))
        cg.setLineWidth(max(3.5, 5.5 * scale))
        cg.strokeEllipse(in: speedRect.insetBy(dx: 5.0 * scale, dy: 5.0 * scale))

        let ratio = max(0.04, min(1.0, speedVal / 90.0))
        let startAng = CGFloat(135.0 * .pi / 180.0)
        let endAng = startAng + CGFloat(270.0 * .pi / 180.0 * ratio)
        let arcColor: CGColor = speedVal >= 65
            ? Self.rgba(1.0, 0.55, 0.18, 0.96)
            : (speedVal >= 35 ? Self.rgba(0.18, 0.92, 0.72, 0.96) : Self.rgba(0.22, 0.76, 1.0, 0.96))
        cg.setStrokeColor(arcColor)
        cg.setLineWidth(max(4.0, 6.0 * scale))
        cg.setLineCap(.round)
        cg.addArc(center: speedCenter, radius: arcRadius, startAngle: startAng, endAngle: endAng, clockwise: false)
        cg.strokePath()
        cg.restoreGState()

        Self.drawText(cg: cg, speedText, in: CGRect(x: speedRect.minX + 8, y: speedRect.minY + speedD * 0.21, width: speedD - 16, height: speedD * 0.44), fontSize: max(18, 38 * scale), bold: true, color: fgColor, alignment: .center)
        Self.drawText(cg: cg, speedUnit, in: CGRect(x: speedRect.minX + 8, y: speedRect.minY + speedD * 0.64, width: speedD - 16, height: speedD * 0.22), fontSize: max(10, 15 * scale), bold: true, color: mutedColor, alignment: .center)
    }

    // MARK: - 3D 车规透视相机几何与 100% 纯 CPU 透视地面扫描线投影（零 Metal/GPU，锁屏丝滑 3D 导航）

    private struct Perspective3DCamera {
        let canvasW: Int
        let canvasH: Int
        let yHorizon: Double
        let anchorX: Double
        let anchorY: Double
        let zCam: Double
        let kZ: Double
        let kX: Double

        init(width: Int, height: Int, speedKph: Double) {
            self.canvasW = width
            self.canvasH = height
            let landscape = width >= height
            self.yHorizon = Double(height) * (landscape ? 0.19 : 0.22)
            self.anchorX = Double(width) * (landscape ? 0.64 : 0.50)
            self.anchorY = Double(height) * (landscape ? 0.75 : 0.70)
            let dy0 = max(40.0, self.anchorY - self.yHorizon)
            // 车速越高视角越舒展，提前看见更远路口
            let dynamicZ = max(54.0, min(92.0, 56.0 + speedKph * 0.52))
            self.zCam = dynamicZ
            self.kZ = dynamicZ * dy0
            self.kX = self.kZ * (landscape ? 1.12 : 1.04)
        }

        func project(rightM: Double, forwardM: Double) -> (point: CGPoint, depthZ: Double)? {
            let z = zCam + forwardM
            guard z >= 10.0 else { return nil }
            let sx = anchorX + (rightM * kX) / z
            let sy = yHorizon + kZ / z
            return (CGPoint(x: sx, y: sy), z)
        }

        func clipSegment(_ a: (Double, Double), _ b: (Double, Double), nearZ: Double = 11.0) -> ((Double, Double), (Double, Double))? {
            let za = zCam + a.1
            let zb = zCam + b.1
            if za < nearZ && zb < nearZ { return nil }
            if za >= nearZ && zb >= nearZ { return (a, b) }
            let denom = zb - za
            guard abs(denom) > 1e-6 else { return nil }
            let t = (nearZ - za) / denom
            let mid = (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t)
            return za < nearZ ? (mid, b) : (a, mid)
        }
    }

    private static func draw3DSkyAndHorizon(cg: CGContext, size: CGSize, yHorizon: CGFloat, dark: Bool) {
        let skyH = max(4, yHorizon + 14)
        let colors: [CGColor] = dark
            ? [rgba(7/255, 11/255, 22/255, 1), rgba(13/255, 24/255, 42/255, 1), rgba(18/255, 36/255, 58/255, 1)]
            : [rgba(116/255, 174/255, 232/255, 1), rgba(184/255, 218/255, 246/255, 1), rgba(222/255, 236/255, 248/255, 1)]
        let locations: [CGFloat] = [0.0, 0.62, 1.0]
        if let grad = CGGradient(colorsSpace: rgbColorSpace, colors: colors as CFArray, locations: locations) {
            cg.saveGState()
            cg.clip(to: CGRect(x: 0, y: 0, width: size.width, height: skyH))
            cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: skyH), options: [])
            cg.restoreGState()
        }
        // 地平线柔光过渡带
        let glowH: CGFloat = 18
        let glowColors: [CGColor] = dark
            ? [rgba(45/255, 212/255, 191/255, 0.0), rgba(56/255, 189/255, 248/255, 0.22), rgba(18/255, 36/255, 58/255, 0.0)]
            : [rgba(1, 1, 1, 0.0), rgba(1, 1, 1, 0.42), rgba(1, 1, 1, 0.0)]
        if let glow = CGGradient(colorsSpace: rgbColorSpace, colors: glowColors as CFArray, locations: [0, 0.5, 1]) {
            cg.saveGState()
            cg.clip(to: CGRect(x: 0, y: max(0, yHorizon - glowH * 0.5), width: size.width, height: glowH))
            cg.drawLinearGradient(glow, start: CGPoint(x: 0, y: yHorizon - glowH * 0.5), end: CGPoint(x: 0, y: yHorizon + glowH * 0.5), options: [])
            cg.restoreGState()
        }
    }

    private func render3DPerspectiveGroundLocked(
        destBase: UnsafeMutableRawPointer,
        destBytesPerRow: Int,
        targetW: Int,
        targetH: Int,
        center: CLLocationCoordinate2D,
        headingDeg: Double,
        camera: Perspective3DCamera,
        dark: Bool
    ) {
        let srcW = 768
        let srcH = 768
        let srcBytesPerRow = srcW * 4
        let needed = srcH * srcBytesPerRow
        if groundScratch.count != needed {
            groundScratch = [UInt8](repeating: 0, count: needed)
        }
        let srcAnchorX = Double(srcW) * 0.50
        let srcAnchorY = Double(srcH) * 0.83
        let srcPpm: Double = 1.42

        // 1) 在可复用 CPU 缓冲中绘制车头朝上 512px 高德真实街图瓦片
        groundScratch.withUnsafeMutableBytes { rawBuf in
            guard let srcBase = rawBuf.baseAddress else { return }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let gCtx = CGContext(
                data: srcBase,
                width: srcW,
                height: srcH,
                bitsPerComponent: 8,
                bytesPerRow: srcBytesPerRow,
                space: Self.rgbColorSpace,
                bitmapInfo: bitmapInfo
            ) else { return }

            gCtx.setAllowsAntialiasing(true)
            gCtx.setShouldAntialias(true)
            gCtx.translateBy(x: 0, y: CGFloat(srcH))
            gCtx.scaleBy(x: 1.0, y: -1.0)
            let baseBg = dark ? Self.rgba(22/255, 29/255, 40/255, 1) : Self.rgba(236/255, 240/255, 245/255, 1)
            gCtx.setFillColor(baseBg)
            gCtx.fill(CGRect(x: 0, y: 0, width: srcW, height: srcH))
            Self.drawHeadingUpRasterTiles(
                cg: gCtx,
                rect: CGRect(x: 0, y: 0, width: srcW, height: srcH),
                center: center,
                anchor: CGPoint(x: srcAnchorX, y: srcAnchorY),
                headingDeg: headingDeg,
                pixelsPerMeter: CGFloat(srcPpm),
                dark: dark,
                tileStore: cpuMapTiles
            )
            gCtx.flush()

            // 2) 纯 CPU 扫描线透视投影 + 4-tap 双线性平滑采样 + 地平线大气远景雾化（~2ms，零 GPU）
            let srcPtr = srcBase.assumingMemoryBound(to: UInt8.self)
            let dstPtr = destBase.assumingMemoryBound(to: UInt8.self)
            let startY = max(0, min(targetH, Int(camera.yHorizon.rounded(.down))))
            let fogBand = max(56.0, Double(targetH) * 0.23)

            // BGRA32 字节序：0=B, 1=G, 2=R, 3=A
            let fogB: Int = dark ? 58 : 248
            let fogG: Int = dark ? 36 : 236
            let fogR: Int = dark ? 18 : 222
            let oobB: Int = dark ? 40 : 245
            let oobG: Int = dark ? 29 : 240
            let oobR: Int = dark ? 22 : 236

            let maxIx = srcW - 2
            let maxIy = srcH - 2
            let maxFixedX = maxIx << 16

            for y in startY..<targetH {
                let dy = max(1.0, Double(y) - camera.yHorizon)
                let z = camera.kZ / dy
                let forwardM = z - camera.zCam
                let srcYf = srcAnchorY - forwardM * srcPpm
                let rowOut = dstPtr.advanced(by: y * destBytesPerRow)

                let fogNorm = max(0.0, min(1.0, 1.0 - dy / fogBand))
                let fogW = Int((fogNorm * fogNorm * 256.0).rounded())
                let invFog = 256 - fogW

                let iy = Int(floor(srcYf))
                if iy < 0 || iy > maxIy {
                    let b = UInt8((oobB * invFog + fogB * fogW) >> 8)
                    let g = UInt8((oobG * invFog + fogG * fogW) >> 8)
                    let r = UInt8((oobR * invFog + fogR * fogW) >> 8)
                    var dOff = 0
                    for _ in 0..<targetW {
                        rowOut[dOff] = b
                        rowOut[dOff + 1] = g
                        rowOut[dOff + 2] = r
                        rowOut[dOff + 3] = 255
                        dOff += 4
                    }
                    continue
                }

                let fy = Int(((srcYf - Double(iy)) * 256.0).rounded())
                let fyClamped = max(0, min(256, fy))
                let invFy = 256 - fyClamped
                let srcRow0 = srcPtr.advanced(by: iy * srcBytesPerRow)
                let srcRow1 = srcRow0.advanced(by: srcBytesPerRow)

                let duPerPx = (z / camera.kX) * srcPpm
                let uStart = srcAnchorX - camera.anchorX * duPerPx
                var uFixed = Int((uStart * 65536.0).rounded())
                let duFixed = Int((duPerPx * 65536.0).rounded())

                var dOff = 0
                for _ in 0..<targetW {
                    if uFixed >= 0 && uFixed <= maxFixedX {
                        let ix = uFixed >> 16
                        let fx = (uFixed >> 8) & 0xFF
                        let invFx = 256 - fx
                        let sOff = ix << 2

                        let b0 = (Int(srcRow0[sOff]) * invFx + Int(srcRow0[sOff + 4]) * fx) >> 8
                        let b1 = (Int(srcRow1[sOff]) * invFx + Int(srcRow1[sOff + 4]) * fx) >> 8
                        let bRaw = (b0 * invFy + b1 * fyClamped) >> 8

                        let g0 = (Int(srcRow0[sOff + 1]) * invFx + Int(srcRow0[sOff + 5]) * fx) >> 8
                        let g1 = (Int(srcRow1[sOff + 1]) * invFx + Int(srcRow1[sOff + 5]) * fx) >> 8
                        let gRaw = (g0 * invFy + g1 * fyClamped) >> 8

                        let r0 = (Int(srcRow0[sOff + 2]) * invFx + Int(srcRow0[sOff + 6]) * fx) >> 8
                        let r1 = (Int(srcRow1[sOff + 2]) * invFx + Int(srcRow1[sOff + 6]) * fx) >> 8
                        let rRaw = (r0 * invFy + r1 * fyClamped) >> 8

                        if fogW > 0 {
                            rowOut[dOff] = UInt8((bRaw * invFog + fogB * fogW) >> 8)
                            rowOut[dOff + 1] = UInt8((gRaw * invFog + fogG * fogW) >> 8)
                            rowOut[dOff + 2] = UInt8((rRaw * invFog + fogR * fogW) >> 8)
                        } else {
                            rowOut[dOff] = UInt8(bRaw)
                            rowOut[dOff + 1] = UInt8(gRaw)
                            rowOut[dOff + 2] = UInt8(rRaw)
                        }
                        rowOut[dOff + 3] = 255
                    } else {
                        rowOut[dOff] = UInt8((oobB * invFog + fogB * fogW) >> 8)
                        rowOut[dOff + 1] = UInt8((oobG * invFog + fogG * fogW) >> 8)
                        rowOut[dOff + 2] = UInt8((oobR * invFog + fogR * fogW) >> 8)
                        rowOut[dOff + 3] = 255
                    }
                    uFixed &+= duFixed
                    dOff += 4
                }
            }
        }
    }

    private static func draw3DPerspectiveRoute(
        cg: CGContext,
        camera: Perspective3DCamera,
        route: [CLLocationCoordinate2D],
        rider: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D?,
        headingDeg: Double,
        dark: Bool
    ) {
        let cosLat = max(0.2, cos(rider.latitude * .pi / 180.0))
        let theta = headingDeg * .pi / 180.0
        let sinT = sin(theta)
        let cosT = cos(theta)

        func toLocalMeters(_ c: CLLocationCoordinate2D) -> (Double, Double) {
            let dx = (c.longitude - rider.longitude) * cosLat * 111_320.0
            let dy = (c.latitude - rider.latitude) * 111_320.0
            return (dx * cosT - dy * sinT, dx * sinT + dy * cosT)
        }

        let localPts = route.map(toLocalMeters)
        var closestIdx = 0
        var minDistSq = Double.greatestFiniteMagnitude
        for (idx, p) in localPts.enumerated() {
            let d2 = p.0 * p.0 + p.1 * p.1
            if d2 < minDistSq {
                minDistSq = d2
                closestIdx = idx
            }
        }

        func drawTaperedPass(indices: Range<Int>, baseWidth: CGFloat, minW: CGFloat, maxW: CGFloat, color: CGColor) {
            guard indices.count >= 2 else { return }
            cg.saveGState()
            cg.setStrokeColor(color)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            for i in indices.lowerBound..<(indices.upperBound - 1) {
                guard let clipped = camera.clipSegment(localPts[i], localPts[i + 1], nearZ: 12.0),
                      let p0 = camera.project(rightM: clipped.0.0, forwardM: clipped.0.1),
                      let p1 = camera.project(rightM: clipped.1.0, forwardM: clipped.1.1) else { continue }
                let zMid = (p0.depthZ + p1.depthZ) * 0.5
                guard zMid < 950.0 else { continue }
                let w = max(minW, min(maxW, baseWidth * CGFloat(camera.zCam / zMid)))
                cg.setLineWidth(w)
                cg.beginPath()
                cg.move(to: p0.point)
                cg.addLine(to: p1.point)
                cg.strokePath()
            }
            cg.restoreGState()
        }

        // 已走过路段（低调半透明灰蓝）
        if closestIdx > 0 {
            drawTaperedPass(indices: 0..<(closestIdx + 1), baseWidth: 16, minW: 3, maxW: 20, color: rgba(100/255, 116/255, 139/255, 0.45))
        }

        // 前方导引路线：4 层立体霓虹丝带（外发光 → 深绿立体边 → 翡翠主带 → 中央高光）
        if closestIdx < localPts.count - 1 {
            let upRange = closestIdx..<localPts.count
            if dark {
                drawTaperedPass(indices: upRange, baseWidth: 42, minW: 8, maxW: 52, color: rgba(24/255, 224/255, 166/255, 0.22))
            }
            drawTaperedPass(indices: upRange, baseWidth: 28, minW: 6, maxW: 36, color: rgba(5/255, 78/255, 58/255, 0.94))
            drawTaperedPass(indices: upRange, baseWidth: 18, minW: 4, maxW: 24, color: rgba(28/255, 229/255, 162/255, 1.0))
            drawTaperedPass(indices: upRange, baseWidth: 5.5, minW: 1.5, maxW: 7.5, color: rgba(178/255, 255/255, 232/255, 0.55))

            // 沿三维地面每 26 米绘制真实透视白色方向箭头
            var accMeters = 14.0
            let spacingMeters = 26.0
            cg.saveGState()
            cg.setStrokeColor(rgba(1, 1, 1, 0.92))
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            for i in closestIdx..<(localPts.count - 1) {
                let a = localPts[i]
                let b = localPts[i + 1]
                let dr = b.0 - a.0
                let df = b.1 - a.1
                let segM = hypot(dr, df)
                guard segM > 0.8 else { continue }
                let ux = dr / segM
                let uy = df / segM
                let px = -uy
                let py = ux
                var dist = accMeters
                while dist < segM {
                    let cx = a.0 + ux * dist
                    let cy = a.1 + uy * dist
                    let z = camera.zCam + cy
                    if z >= 18.0 && z <= 460.0 {
                        let arrowLen = 3.2
                        let arrowHalfW = 2.6
                        if let tip = camera.project(rightM: cx + ux * arrowLen, forwardM: cy + uy * arrowLen),
                           let left = camera.project(rightM: cx - ux * (arrowLen * 0.6) - px * arrowHalfW, forwardM: cy - uy * (arrowLen * 0.6) - py * arrowHalfW),
                           let right = camera.project(rightM: cx - ux * (arrowLen * 0.6) + px * arrowHalfW, forwardM: cy - uy * (arrowLen * 0.6) + py * arrowHalfW) {
                            let lw = max(1.2, min(3.2, 2.6 * CGFloat(camera.zCam / z)))
                            cg.setLineWidth(lw)
                            cg.beginPath()
                            cg.move(to: left.point)
                            cg.addLine(to: tip.point)
                            cg.addLine(to: right.point)
                            cg.strokePath()
                        }
                    }
                    dist += spacingMeters
                }
                accMeters = dist - segM
            }
            cg.restoreGState()
        }

        // 终点 3D 光柱地标
        if let dest = destination {
            let localD = toLocalMeters(dest)
            if let dp = camera.project(rightM: localD.0, forwardM: localD.1), dp.depthZ < 900.0 {
                let s = max(0.45, min(1.3, CGFloat(camera.zCam / dp.depthZ)))
                let pt = dp.point
                cg.saveGState()
                // 地面椭圆波纹
                cg.setFillColor(rgba(249/255, 115/255, 22/255, 0.30))
                cg.fillEllipse(in: CGRect(x: pt.x - 22 * s, y: pt.y - 10 * s, width: 44 * s, height: 20 * s))
                // 垂直光柱
                cg.setStrokeColor(rgba(251/255, 146/255, 60/255, 0.90))
                cg.setLineWidth(max(2.0, 3.6 * s))
                cg.move(to: pt)
                cg.addLine(to: CGPoint(x: pt.x, y: pt.y - 34 * s))
                cg.strokePath()
                cg.restoreGState()
                let head = CGPoint(x: pt.x, y: pt.y - 36 * s)
                drawDot(cg: cg, at: head, radius: 12 * s, color: rgba(1, 1, 1, 1))
                drawDot(cg: cg, at: head, radius: 8.5 * s, color: rgba(249/255, 115/255, 22/255, 1))
            }
        }
    }

    /// 3D 透视平面贴地车标（带压扁椭圆地面光环、双翼高光斜面与投影）
    private static func draw3DRiderPuck(cg: CGContext, at pt: CGPoint, scale: CGFloat) {
        cg.saveGState()
        // 贴地雷达光晕椭圆（透视压扁 0.54×）
        let outerR = 38 * scale
        cg.setFillColor(rgba(56/255, 189/255, 248/255, 0.22))
        cg.fillEllipse(in: CGRect(x: pt.x - outerR, y: pt.y - outerR * 0.52, width: outerR * 2, height: outerR * 1.04))
        let midR = 25 * scale
        cg.setStrokeColor(rgba(125/255, 211/255, 252/255, 0.55))
        cg.setLineWidth(max(1.5, 2.0 * scale))
        cg.strokeEllipse(in: CGRect(x: pt.x - midR, y: pt.y - midR * 0.52, width: midR * 2, height: midR * 1.04))

        // 车标底部接地暗影
        let shR = 19 * scale
        cg.setFillColor(rgba(0, 0, 0, 0.42))
        cg.fillEllipse(in: CGRect(x: pt.x - shR, y: pt.y - shR * 0.36 + 5 * scale, width: shR * 2, height: shR * 0.72))

        // 3D 斜面立体导航箭头（左翼亮青蓝 + 右翼深钴蓝，营造立体受光棱线）
        let r = 21 * scale
        let tip = CGPoint(x: pt.x, y: pt.y - r * 1.08)
        let left = CGPoint(x: pt.x - r * 0.88, y: pt.y + r * 0.70)
        let right = CGPoint(x: pt.x + r * 0.88, y: pt.y + r * 0.70)
        let notch = CGPoint(x: pt.x, y: pt.y + r * 0.30)

        // 左翼亮面
        cg.beginPath()
        cg.move(to: tip)
        cg.addLine(to: left)
        cg.addLine(to: notch)
        cg.closePath()
        cg.setFillColor(rgba(56/255, 189/255, 248/255, 1.0))
        cg.fillPath()

        // 右翼暗面
        cg.beginPath()
        cg.move(to: tip)
        cg.addLine(to: right)
        cg.addLine(to: notch)
        cg.closePath()
        cg.setFillColor(rgba(29/255, 118/255, 242/255, 1.0))
        cg.fillPath()

        // 锐利纯白外描边
        cg.beginPath()
        cg.move(to: tip)
        cg.addLine(to: right)
        cg.addLine(to: notch)
        cg.addLine(to: left)
        cg.closePath()
        cg.setStrokeColor(rgba(1, 1, 1, 0.96))
        cg.setLineWidth(max(2.2, 2.8 * scale))
        cg.setLineJoin(.round)
        cg.strokePath()
        cg.restoreGState()
    }

    // MARK: - 渲染模式 A：全屏 3D 透视 / 2D 高清纯 CPU 真实街道地图 + 统一导航浮卡 HUD

    private func drawZLinkOledVectorFrame(
        cg: CGContext,
        destBase: UnsafeMutableRawPointer,
        destBytesPerRow: Int,
        targetW: Int,
        targetH: Int,
        size: CGSize,
        clockStr: String,
        speedText: String,
        speedVal: Double,
        origin: CLLocationCoordinate2D?,
        destination: CLLocationCoordinate2D?,
        route: [CLLocationCoordinate2D],
        heading: Double,
        inBackground: Bool
    ) {
        let mapRect = CGRect(origin: .zero, size: size)
        let mapBaseBg = dark ? Self.rgba(22/255, 29/255, 40/255, 1) : Self.rgba(236/255, 240/255, 245/255, 1)
        cg.setFillColor(mapBaseBg)
        cg.fill(mapRect)

        let cyan = Self.rgba(28/255, 229/255, 162/255, 1)
        let green = Self.rgba(34/255, 197/255, 94/255, 1)
        let amber = Self.rgba(249/255, 115/255, 22/255, 1)
        let blue = Self.rgba(59/255, 130/255, 246/255, 1)

        let landscape = size.width >= size.height
        let use3D = perspective3D && !overview && origin != nil
        let tileDark = dark
        let aheadMeters = max(180.0, min(420.0, 195.0 + speedVal * 3.8))
        let pixelsPerMeter = (size.height * 0.60) / CGFloat(aheadMeters)

        if use3D, let rider = origin {
            let camera = Perspective3DCamera(width: targetW, height: targetH, speedKph: speedVal)
            // 1. 顶部车规大气天际线渐变 + 柔光地平线
            Self.draw3DSkyAndHorizon(cg: cg, size: size, yHorizon: CGFloat(camera.yHorizon), dark: tileDark)
            cg.flush()
            // 2. 纯 CPU 扫描线 3D 透视投影高德 512px 真实街图 + 远景雾化
            render3DPerspectiveGroundLocked(
                destBase: destBase,
                destBytesPerRow: destBytesPerRow,
                targetW: targetW,
                targetH: targetH,
                center: rider,
                headingDeg: heading,
                camera: camera,
                dark: tileDark
            )
            // 3. 三维透视立体霓虹导引丝带 + 真实地面透视方向箭头 + 终点光柱
            if !cruise && route.count >= 2 {
                Self.draw3DPerspectiveRoute(
                    cg: cg,
                    camera: camera,
                    route: route,
                    rider: rider,
                    destination: destination ?? route.last,
                    headingDeg: heading,
                    dark: tileDark
                )
            }
            // 4. 贴地 3D 立体车标
            let puckScale = max(0.85, min(1.35, min(size.width, size.height) / 560.0))
            Self.draw3DRiderPuck(cg: cg, at: CGPoint(x: camera.anchorX, y: camera.anchorY), scale: puckScale)
        } else {
            let anchorX = landscape ? size.width * 0.65 : size.width * 0.50
            let anchorY = landscape ? size.height * 0.66 : size.height * 0.62
            let anchor = CGPoint(x: anchorX, y: anchorY)

            if !cruise && route.count >= 2 {
                if overview || origin == nil {
                    let overviewRect = landscape
                        ? CGRect(x: size.width * 0.42, y: 18, width: size.width * 0.56, height: size.height - 36)
                        : CGRect(x: 18, y: size.height * 0.24, width: size.width - 36, height: size.height * 0.56)
                    Self.drawOverviewRasterTiles(cg: cg, fullRect: mapRect, focusRect: overviewRect, route: route, dark: tileDark, tileStore: cpuMapTiles)
                    Self.drawOverviewVectorRoute(cg: cg, rect: overviewRect, route: route, rider: origin, cyan: cyan, green: green, amber: amber, blue: blue)
                } else if let rider = origin {
                    Self.drawHeadingUpRasterTiles(
                        cg: cg,
                        rect: mapRect,
                        center: rider,
                        anchor: anchor,
                        headingDeg: heading,
                        pixelsPerMeter: pixelsPerMeter,
                        dark: tileDark,
                        tileStore: cpuMapTiles
                    )
                    Self.drawHeadingUpVectorRoute(
                        cg: cg,
                        rect: mapRect,
                        anchor: anchor,
                        aheadMeters: aheadMeters,
                        pixelsPerMeter: pixelsPerMeter,
                        route: route,
                        rider: rider,
                        destination: destination ?? route.last,
                        headingDeg: heading,
                        cyan: cyan,
                        green: green,
                        amber: amber,
                        blue: blue
                    )
                }
            } else if let rider = origin {
                let cruiseAhead = max(210.0, min(460.0, 220.0 + speedVal * 4.2))
                let cruisePpm = (size.height * 0.58) / CGFloat(cruiseAhead)
                Self.drawHeadingUpRasterTiles(
                    cg: cg,
                    rect: mapRect,
                    center: rider,
                    anchor: anchor,
                    headingDeg: heading,
                    pixelsPerMeter: cruisePpm,
                    dark: tileDark,
                    tileStore: cpuMapTiles
                )
                Self.drawDot(cg: cg, at: anchor, radius: 28, color: Self.rgba(59/255, 130/255, 246/255, 0.26))
                Self.drawRiderChevron(cg: cg, at: anchor, radius: 17, rotationRad: 0)
            } else {
                Self.drawMapGrid(cg: cg, rect: mapRect)
                Self.drawCruiseVectorRadar(
                    cg: cg,
                    rect: landscape ? CGRect(x: size.width * 0.44, y: 20, width: size.width * 0.54, height: size.height - 40) : mapRect,
                    headingDeg: heading,
                    vehicleName: vehicleName,
                    voltageText: voltageText,
                    powerText: powerText,
                    cyan: cyan,
                    blue: blue
                )
            }
        }

        // 5. 叠加与前台完全统一的玻璃浮卡 HUD（转向大卡 + 左下车况剩余卡 + 右上动态霓虹车速圆表）
        drawForegroundHudOverlay(cg: cg, size: size, clockStr: clockStr, speedText: speedText, speedVal: speedVal)

        // 6. 右下角清爽比例尺与 3D/2D/锁屏状态胶囊
        let scaleFactor = min(size.width / 760.0, size.height / 480.0)
        let pillBg = dark ? Self.rgba(0.05, 0.08, 0.14, 0.84) : Self.rgba(1, 1, 1, 0.90)
        let pillBorder = dark ? Self.rgba(0.45, 0.85, 1.0, 0.22) : Self.rgba(0, 0, 0, 0.10)
        let pillText = dark ? Self.rgba(0.92, 0.95, 0.99, 1) : Self.rgba(0.12, 0.16, 0.22, 1)
        let badgeW = 156.0 * scaleFactor
        let badgeH = 30.0 * scaleFactor
        let badgeRect = CGRect(x: size.width - 16 * scaleFactor - badgeW, y: size.height - 16 * scaleFactor - badgeH, width: badgeW, height: badgeH)
        Self.fillRoundedRect(cg: cg, rect: badgeRect, radius: badgeH * 0.5, fill: pillBg, stroke: pillBorder, lineWidth: 1)
        let dimTag = overview ? "全览" : (use3D ? "3D 透视" : (headingMode == "North" ? "2D 正北" : "2D 车头"))
        let statusTag = inBackground ? "● 锁屏 · \(dimTag)" : dimTag
        Self.drawText(cg: cg, statusTag, in: CGRect(x: badgeRect.minX + 6, y: badgeRect.minY + 6 * scaleFactor, width: badgeRect.width - 12, height: badgeH - 10 * scaleFactor), fontSize: max(11, 13 * scaleFactor), bold: true, color: inBackground ? green : pillText, alignment: .center)

        if origin != nil && !overview && !use3D {
            let scaleMeters: Double = aheadMeters >= 300 ? 200 : 100
            let barW = max(56, min(140, CGFloat(scaleMeters) * pixelsPerMeter))
            let barX = badgeRect.minX - 16 * scaleFactor - barW
            let barY = size.height - 20 * scaleFactor
            cg.saveGState()
            cg.setStrokeColor(pillText)
            cg.setLineWidth(2.2)
            cg.move(to: CGPoint(x: barX, y: barY - 6))
            cg.addLine(to: CGPoint(x: barX, y: barY))
            cg.addLine(to: CGPoint(x: barX + barW, y: barY))
            cg.addLine(to: CGPoint(x: barX + barW, y: barY - 6))
            cg.strokePath()
            cg.restoreGState()
            Self.drawText(cg: cg, "\(Int(scaleMeters)) m", in: CGRect(x: barX, y: barY - 24 * scaleFactor, width: barW, height: 18 * scaleFactor), fontSize: max(11, 13 * scaleFactor), bold: true, color: pillText, alignment: .center)
        }
    }

    // MARK: - 纯 CPU 高德 GCJ-02 高清 512px 真实街道地图瓦片投影与拼接（零 Metal/GPU，锁屏 100% 持续绘路）

    private static func mercatorWorldPixel(lat: Double, lon: Double, zoom: Int) -> CGPoint {
        let scale = 256.0 * pow(2.0, Double(zoom))
        let clampedLat = max(-85.05112878, min(85.05112878, lat))
        let sinLat = sin(clampedLat * .pi / 180.0)
        let x = (lon + 180.0) / 360.0 * scale
        let y = (0.5 - log((1.0 + sinLat) / (1.0 - sinLat)) / (4.0 * .pi)) * scale
        return CGPoint(x: x, y: y)
    }

    private static func drawHeadingUpRasterTiles(
        cg: CGContext,
        rect: CGRect,
        center: CLLocationCoordinate2D,
        anchor: CGPoint,
        headingDeg: Double,
        pixelsPerMeter: CGFloat,
        dark: Bool,
        tileStore: OffscreenCpuMapTileStore
    ) {
        let cosLat = max(0.2, cos(center.latitude * .pi / 180.0))
        // 根据目标屏幕比例尺选择最接近高德 512px 清晰度的整数瓦片缩放级 z (14...18)
        var chosenZ = 16
        var bestScore = Double.greatestFiniteMagnitude
        for z in 14...18 {
            let mPerWorldPx = (156_543.03392 * cosLat) / pow(2.0, Double(z))
            // 512px 瓦片在 1.35× 逻辑拉伸内依然锐利清晰，优先保证城市支路和汉字路名易读
            let k = Double(pixelsPerMeter) * mPerWorldPx
            let score = abs(log2(max(0.05, k / 1.15)))
            if score < bestScore {
                bestScore = score
                chosenZ = z
            }
        }
        let mPerWorldPx = (156_543.03392 * cosLat) / pow(2.0, Double(chosenZ))
        let worldToCanvas = CGFloat(Double(pixelsPerMeter) * mPerWorldPx)
        guard worldToCanvas > 0.05, worldToCanvas < 20 else { return }

        let centerWorld = mercatorWorldPixel(lat: center.latitude, lon: center.longitude, zoom: chosenZ)
        let maxDx = max(abs(anchor.x - rect.minX), abs(rect.maxX - anchor.x))
        let maxDy = max(abs(anchor.y - rect.minY), abs(rect.maxY - anchor.y))
        let canvasRadius = hypot(maxDx, maxDy)
        let worldRadius = canvasRadius / worldToCanvas

        let maxIndex = (1 << chosenZ) - 1
        let minTx = max(0, Int(floor((centerWorld.x - worldRadius) / 256.0)))
        let maxTx = min(maxIndex, Int(floor((centerWorld.x + worldRadius) / 256.0)))
        let minTy = max(0, Int(floor((centerWorld.y - worldRadius) / 256.0)))
        let maxTy = min(maxIndex, Int(floor((centerWorld.y + worldRadius) / 256.0)))
        guard minTx <= maxTx, minTy <= maxTy, (maxTx - minTx + 1) * (maxTy - minTy + 1) <= 64 else { return }

        cg.saveGState()
        cg.interpolationQuality = .high
        cg.translateBy(x: anchor.x, y: anchor.y)
        cg.rotate(by: CGFloat(-headingDeg * .pi / 180.0))

        for ty in minTy...maxTy {
            for tx in minTx...maxTx {
                guard let tileImg = tileStore.tileOrFetch(z: chosenZ, x: tx, y: ty, dark: dark) else { continue }
                let tileWorldX = CGFloat(tx * 256)
                let tileWorldY = CGFloat(ty * 256)
                let drawX = (tileWorldX - centerWorld.x) * worldToCanvas
                let drawY = (tileWorldY - centerWorld.y) * worldToCanvas
                let tileSide = 256.0 * worldToCanvas + 0.8
                cg.saveGState()
                cg.translateBy(x: drawX, y: drawY + tileSide)
                cg.scaleBy(x: 1.0, y: -1.0)
                cg.draw(tileImg, in: CGRect(x: 0, y: 0, width: tileSide, height: tileSide))
                cg.restoreGState()
            }
        }
        cg.restoreGState()
    }

    private static func drawOverviewRasterTiles(
        cg: CGContext,
        fullRect: CGRect,
        focusRect: CGRect,
        route: [CLLocationCoordinate2D],
        dark: Bool,
        tileStore: OffscreenCpuMapTileStore
    ) {
        let lats = route.map(\.latitude)
        let lons = route.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else { return }
        let midLat = (minLat + maxLat) * 0.5
        let midLon = (minLon + maxLon) * 0.5
        let cosLat = max(0.2, cos(midLat * .pi / 180.0))
        let spanX = max((maxLon - minLon) * cosLat, 1e-5)
        let spanY = max(maxLat - minLat, 1e-5)

        let pad: CGFloat = 44
        let availW = max(10, focusRect.width - pad * 2)
        let availH = max(10, focusRect.height - pad * 2)
        let degScale = min(availW / CGFloat(spanX), availH / CGFloat(spanY))
        let pixelsPerMeter = degScale / 111_320.0
        let anchor = CGPoint(x: focusRect.midX, y: focusRect.midY)

        drawHeadingUpRasterTiles(
            cg: cg,
            rect: fullRect,
            center: CLLocationCoordinate2D(latitude: midLat, longitude: midLon),
            anchor: anchor,
            headingDeg: 0,
            pixelsPerMeter: pixelsPerMeter,
            dark: dark,
            tileStore: tileStore
        )
    }

    // MARK: - 亮屏/路线变更时提前预缓存沿途 512px 高清街道瓦片（锁屏瞬间零等待出完整道路）

    private func prefetchRouteTilesLocked(force: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && now - lastTilePrefetchAt < 12.0 { return }
        guard let origin = originGcj else { return }
        lastTilePrefetchAt = now

        let zoomLevels: [Int] = perspective3D ? [17, 16] : [16]
        let isDark = dark

        for z in zoomLevels {
            let maxIdx = (1 << z) - 1
            var coordsToWarm: [(Int, Int)] = []
            var seen = Set<Int64>()

            func enqueue(lat: Double, lon: Double, radius: Int) {
                let world = Self.mercatorWorldPixel(lat: lat, lon: lon, zoom: z)
                let cx = max(0, min(maxIdx, Int(floor(world.x / 256.0))))
                let cy = max(0, min(maxIdx, Int(floor(world.y / 256.0))))
                for dy in -radius...radius {
                    for dx in -radius...radius {
                        let tx = max(0, min(maxIdx, cx + dx))
                        let ty = max(0, min(maxIdx, cy + dy))
                        let key = (Int64(tx) << 24) | Int64(ty)
                        if seen.insert(key).inserted {
                            coordsToWarm.append((tx, ty))
                        }
                    }
                }
            }

            // 1) 当前骑手周边 3x3 宫格立即可见瓦片
            enqueue(lat: origin.latitude, lon: origin.longitude, radius: 1)

            // 2) 沿规划路线均匀采样节点，锁屏后沿途街区道路提前落盘
            let routeBudget = (z == 17) ? 28 : 20
            if routeGcj.count >= 2 {
                let step = max(1, routeGcj.count / 14)
                var idx = 0
                while idx < routeGcj.count && coordsToWarm.count < routeBudget {
                    let p = routeGcj[idx]
                    enqueue(lat: p.latitude, lon: p.longitude, radius: 0)
                    idx += step
                }
                if let last = routeGcj.last, coordsToWarm.count < routeBudget + 2 {
                    enqueue(lat: last.latitude, lon: last.longitude, radius: 0)
                }
            }

            for (tx, ty) in coordsToWarm {
                _ = cpuMapTiles.tileOrFetch(z: z, x: tx, y: ty, dark: isDark)
            }
        }
    }

    // MARK: - 渲染模式 B：前台 Apple MapKit 实景底图 + 纯 CoreGraphics/CoreText HUD 叠加

    private func drawMapKitSnapshotFrame(
        cg: CGContext,
        size: CGSize,
        snapshot: MKMapSnapshotter.Snapshot,
        clockStr: String,
        speedText: String,
        speedVal: Double,
        origin: CLLocationCoordinate2D?,
        destination: CLLocationCoordinate2D?,
        route: [CLLocationCoordinate2D],
        heading: Double
    ) {
        let rect = CGRect(origin: .zero, size: size)
        let snapSize = snapshot.image.size
        let sx = snapSize.width > 1 ? (size.width / snapSize.width) : 1.0
        let sy = snapSize.height > 1 ? (size.height / snapSize.height) : 1.0

        if let mapCG = snapshot.image.cgImage {
            cg.saveGState()
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: 1.0, y: -1.0)
            cg.draw(mapCG, in: rect)
            cg.restoreGState()
        } else {
            cg.setFillColor(Self.rgba(0.05, 0.08, 0.13, 1))
            cg.fill(rect)
        }

        func scaledSnapPoint(_ c: CLLocationCoordinate2D) -> CGPoint {
            let p = snapshot.point(for: c)
            return CGPoint(x: p.x * sx, y: p.y * sy)
        }

        // 路线与起终点标记（与锁屏高清街图统一采用立体翡翠绿导引线 + 方向箭头）
        if !cruise && route.count >= 2 {
            let pts = route.map(scaledSnapPoint)
            let outlineW = max(12, min(size.width, size.height) * 0.026)
            let fillW = max(7.5, min(size.width, size.height) * 0.016)
            Self.strokePolyline(cg: cg, points: pts, color: Self.rgba(6/255, 78/255, 59/255, 0.90), lineWidth: outlineW)
            Self.strokePolyline(cg: cg, points: pts, color: Self.rgba(32/255, 211/255, 152/255, 1.0), lineWidth: fillW)
            Self.drawRouteDirectionChevrons(cg: cg, points: pts, bounds: rect, spacing: 56)
        }
        if !cruise, let dest = destination {
            let dp = scaledSnapPoint(dest)
            let r = max(8, min(size.width, size.height) * 0.018)
            Self.drawDot(cg: cg, at: dp, radius: r + 3, color: Self.rgba(1, 1, 1, 1))
            Self.drawDot(cg: cg, at: dp, radius: r, color: Self.rgba(1.0, 0.34, 0.20, 1))
        }
        if let orig = origin {
            let op = scaledSnapPoint(orig)
            let r = max(12, min(size.width, size.height) * 0.024)
            let relAngle: CGFloat = overview ? CGFloat(heading * .pi / 180.0) : 0
            Self.drawRiderChevron(cg: cg, at: op, radius: r, rotationRad: relAngle)
        }

        // 复用统一 HUD 浮卡叠加层，确保亮屏与锁屏 1:1 一致
        drawForegroundHudOverlay(cg: cg, size: size, clockStr: clockStr, speedText: speedText, speedVal: speedVal)
    }

    // MARK: - 纯 CPU CoreGraphics / CoreText 矢量绘制辅助（100% 线程安全）

    private static func strokePolyline(cg: CGContext, points: [CGPoint], color: CGColor, lineWidth: CGFloat) {
        guard points.count >= 2 else { return }
        cg.saveGState()
        cg.setStrokeColor(color)
        cg.setLineWidth(lineWidth)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.beginPath()
        cg.move(to: points[0])
        for i in 1..<points.count {
            cg.addLine(to: points[i])
        }
        cg.strokePath()
        cg.restoreGState()
    }

    private static func drawMapGrid(cg: CGContext, rect: CGRect) {
        cg.saveGState()
        cg.setStrokeColor(rgba(1, 1, 1, 0.045))
        cg.setLineWidth(1)
        var x = rect.minX + 36
        while x < rect.maxX {
            cg.move(to: CGPoint(x: x, y: rect.minY))
            cg.addLine(to: CGPoint(x: x, y: rect.maxY))
            x += 52
        }
        var y = rect.minY + 36
        while y < rect.maxY {
            cg.move(to: CGPoint(x: rect.minX, y: y))
            cg.addLine(to: CGPoint(x: rect.maxX, y: y))
            y += 52
        }
        cg.strokePath()
        cg.restoreGState()
    }

    private static func drawHeadingUpVectorRoute(
        cg: CGContext,
        rect: CGRect,
        anchor: CGPoint,
        aheadMeters: Double,
        pixelsPerMeter: CGFloat,
        route: [CLLocationCoordinate2D],
        rider: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D?,
        headingDeg: Double,
        cyan: CGColor,
        green: CGColor,
        amber: CGColor,
        blue: CGColor
    ) {
        let cosLat = max(0.2, cos(rider.latitude * .pi / 180.0))
        let theta = headingDeg * .pi / 180.0
        let sinT = sin(theta)
        let cosT = cos(theta)

        func project(_ c: CLLocationCoordinate2D) -> CGPoint {
            let dx = (c.longitude - rider.longitude) * cosLat * 111_320.0
            let dy = (c.latitude - rider.latitude) * 111_320.0
            let rightM = dx * cosT - dy * sinT
            let forwardM = dx * sinT + dy * cosT
            return CGPoint(
                x: anchor.x + CGFloat(rightM) * pixelsPerMeter,
                y: anchor.y - CGFloat(forwardM) * pixelsPerMeter
            )
        }

        var closestIdx = 0
        var minDistSq = Double.greatestFiniteMagnitude
        for (idx, pt) in route.enumerated() {
            let dx = (pt.longitude - rider.longitude) * cosLat
            let dy = pt.latitude - rider.latitude
            let d2 = dx * dx + dy * dy
            if d2 < minDistSq {
                minDistSq = d2
                closestIdx = idx
            }
        }

        let projected = route.map(project)

        if closestIdx > 0 {
            strokePolyline(cg: cg, points: Array(projected[0...closestIdx]), color: rgba(100/255, 116/255, 139/255, 0.55), lineWidth: 10)
        }

        if closestIdx < projected.count - 1 {
            let upcomingPts = Array(projected[closestIdx..<projected.count])
            // 双层高对比立体导引线（深绿外轮廓 + 亮翡翠主线 + 沿线白色行进方向小箭头）
            strokePolyline(cg: cg, points: upcomingPts, color: rgba(6/255, 78/255, 59/255, 0.92), lineWidth: 18)
            strokePolyline(cg: cg, points: upcomingPts, color: cyan, lineWidth: 11.5)
            drawRouteDirectionChevrons(cg: cg, points: upcomingPts, bounds: rect, spacing: 56)
        }

        if let firstPt = projected.first, rect.insetBy(dx: -20, dy: -20).contains(firstPt) {
            drawDot(cg: cg, at: firstPt, radius: 7.5, color: green)
        }
        if let dest = destination {
            let dp = project(dest)
            if rect.insetBy(dx: -20, dy: -20).contains(dp) {
                drawDot(cg: cg, at: dp, radius: 14, color: rgba(1, 1, 1, 1))
                drawDot(cg: cg, at: dp, radius: 10, color: amber)
            }
        }

        drawDot(cg: cg, at: anchor, radius: 30, color: rgba(59/255, 130/255, 246/255, 0.24))
        drawRiderChevron(cg: cg, at: anchor, radius: 17, rotationRad: 0)
        _ = aheadMeters
    }

    private static func drawRouteDirectionChevrons(cg: CGContext, points: [CGPoint], bounds: CGRect, spacing: CGFloat) {
        guard points.count >= 2 else { return }
        let expanded = bounds.insetBy(dx: -24, dy: -24)
        var acc: CGFloat = spacing * 0.55
        cg.saveGState()
        cg.setStrokeColor(rgba(1, 1, 1, 0.92))
        cg.setLineWidth(2.4)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let segLen = hypot(dx, dy)
            guard segLen > 2 else { continue }
            var dist = acc
            while dist < segLen {
                let t = dist / segLen
                let px = a.x + dx * t
                let py = a.y + dy * t
                if expanded.contains(CGPoint(x: px, y: py)) {
                    let angle = atan2(dy, dx)
                    cg.saveGState()
                    cg.translateBy(x: px, y: py)
                    cg.rotate(by: angle)
                    cg.move(to: CGPoint(x: -4.2, y: -4.0))
                    cg.addLine(to: CGPoint(x: 3.8, y: 0))
                    cg.addLine(to: CGPoint(x: -4.2, y: 4.0))
                    cg.strokePath()
                    cg.restoreGState()
                }
                dist += spacing
            }
            acc = dist - segLen
        }
        cg.restoreGState()
    }

    private static func drawOverviewVectorRoute(
        cg: CGContext,
        rect: CGRect,
        route: [CLLocationCoordinate2D],
        rider: CLLocationCoordinate2D?,
        cyan: CGColor,
        green: CGColor,
        amber: CGColor,
        blue: CGColor
    ) {
        let lats = route.map(\.latitude)
        let lons = route.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else { return }

        let midLatRad = ((minLat + maxLat) * 0.5) * .pi / 180.0
        let cosLat = max(0.2, cos(midLatRad))
        let spanX = max((maxLon - minLon) * cosLat, 1e-5)
        let spanY = max(maxLat - minLat, 1e-5)

        let pad: CGFloat = 48
        let availW = max(10, rect.width - pad * 2)
        let availH = max(10, rect.height - pad * 2)
        let scale = min(availW / CGFloat(spanX), availH / CGFloat(spanY))
        let drawW = CGFloat(spanX) * scale
        let drawH = CGFloat(spanY) * scale
        let ox = rect.minX + (rect.width - drawW) * 0.5
        let oy = rect.minY + (rect.height - drawH) * 0.5

        func mapPoint(_ c: CLLocationCoordinate2D) -> CGPoint {
            let x = ox + CGFloat((c.longitude - minLon) * cosLat) * scale
            let y = oy + (drawH - CGFloat(c.latitude - minLat) * scale)
            return CGPoint(x: x, y: y)
        }

        let pts = route.map(mapPoint)
        strokePolyline(cg: cg, points: pts, color: rgba(6/255, 78/255, 59/255, 0.90), lineWidth: 15)
        strokePolyline(cg: cg, points: pts, color: cyan, lineWidth: 9)
        drawRouteDirectionChevrons(cg: cg, points: pts, bounds: rect, spacing: 64)

        drawDot(cg: cg, at: pts[0], radius: 8, color: green)
        drawDot(cg: cg, at: pts[pts.count - 1], radius: 9.5, color: amber)

        if let rider {
            let rp = mapPoint(rider)
            if rect.insetBy(dx: 8, dy: 8).contains(rp) {
                drawDot(cg: cg, at: rp, radius: 16, color: rgba(59/255, 130/255, 246/255, 0.32))
                drawDot(cg: cg, at: rp, radius: 8.5, color: rgba(1, 1, 1, 1))
                drawDot(cg: cg, at: rp, radius: 5.5, color: blue)
            }
        }
    }

    private static func drawCruiseVectorRadar(
        cg: CGContext,
        rect: CGRect,
        headingDeg: Double,
        vehicleName: String,
        voltageText: String,
        powerText: String,
        cyan: CGColor,
        blue: CGColor
    ) {
        let center = CGPoint(x: rect.midX, y: rect.midY - 8)
        cg.saveGState()
        cg.setStrokeColor(rgba(56/255, 189/255, 248/255, 0.20))
        cg.setLineWidth(1.5)
        for r in [66.0, 124.0, 182.0] {
            let rad = CGFloat(r)
            cg.strokeEllipse(in: CGRect(x: center.x - rad, y: center.y - rad, width: rad * 2, height: rad * 2))
        }
        cg.restoreGState()

        let theta = headingDeg * .pi / 180.0
        let northX = center.x - CGFloat(sin(theta)) * 182
        let northY = center.y - CGFloat(cos(theta)) * 182
        drawDot(cg: cg, at: CGPoint(x: northX, y: northY), radius: 11, color: rgba(239/255, 68/255, 68/255, 0.88))
        drawText(cg: cg, "N", in: CGRect(x: northX - 9, y: northY - 8, width: 18, height: 18), fontSize: 12, bold: true, color: rgba(1, 1, 1, 1), alignment: .center)

        drawDot(cg: cg, at: center, radius: 24, color: rgba(59/255, 130/255, 246/255, 0.26))
        drawRiderChevron(cg: cg, at: center, radius: 15, rotationRad: 0)

        let infoParts = [vehicleName, voltageText.isEmpty ? nil : voltageText, powerText.isEmpty ? nil : powerText].compactMap { $0 }
        let footer = infoParts.isEmpty ? "极核实时巡航 · 锁屏后台持续更新" : infoParts.joined(separator: " · ")
        drawText(cg: cg, footer, in: CGRect(x: rect.minX + 16, y: rect.maxY - 44, width: rect.width - 32, height: 26), fontSize: 18, bold: true, color: rgba(0.74, 0.74, 0.74, 1), alignment: .center)
    }

    private static func drawRiderChevron(cg: CGContext, at pt: CGPoint, radius: CGFloat, rotationRad: CGFloat) {
        cg.saveGState()
        cg.translateBy(x: pt.x, y: pt.y)
        cg.rotate(by: rotationRad)
        cg.beginPath()
        cg.move(to: CGPoint(x: 0, y: -radius))
        cg.addLine(to: CGPoint(x: radius * 0.76, y: radius * 0.85))
        cg.addLine(to: CGPoint(x: 0, y: radius * 0.42))
        cg.addLine(to: CGPoint(x: -radius * 0.76, y: radius * 0.85))
        cg.closePath()
        cg.setFillColor(rgba(0.08, 0.62, 1.0, 1.0))
        cg.setStrokeColor(rgba(1, 1, 1, 1))
        cg.setLineWidth(max(2.2, radius * 0.16))
        cg.setLineJoin(.round)
        cg.drawPath(using: .fillStroke)
        cg.restoreGState()
    }

    private static func fillRoundedRect(cg: CGContext, rect: CGRect, radius: CGFloat, fill: CGColor, stroke: CGColor? = nil, lineWidth: CGFloat = 1) {
        guard rect.width > 0, rect.height > 0 else { return }
        let r = max(0, min(radius, min(rect.width, rect.height) * 0.5))
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        cg.saveGState()
        cg.addPath(path)
        cg.setFillColor(fill)
        cg.fillPath()
        if let stroke {
            cg.addPath(path)
            cg.setStrokeColor(stroke)
            cg.setLineWidth(lineWidth)
            cg.strokePath()
        }
        cg.restoreGState()
    }

    private static func drawDot(cg: CGContext, at pt: CGPoint, radius: CGFloat, color: CGColor) {
        cg.saveGState()
        cg.setFillColor(color)
        cg.fillEllipse(in: CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2))
        cg.restoreGState()
    }

    private static func drawMetricColumn(cg: CGContext, title: String, value: String, unit: String, x: CGFloat, y: CGFloat, width: CGFloat, valueColor: CGColor) {
        let combined = unit.isEmpty ? value : "\(value) \(unit)"
        drawText(cg: cg, combined, in: CGRect(x: x, y: y, width: width, height: 32), fontSize: 22, bold: true, color: valueColor, alignment: .center)
        drawText(cg: cg, title, in: CGRect(x: x, y: y + 34, width: width, height: 20), fontSize: 14, bold: false, color: rgba(0.58, 0.58, 0.58, 1), alignment: .center)
    }

    private static func makeCTFont(size: CGFloat, bold: Bool) -> CTFont {
        let sz = max(8, size)
        let base = CTFontCreateUIFontForLanguage(.system, sz, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, sz, nil)
        if bold, let boldFont = CTFontCreateCopyWithSymbolicTraits(base, sz, nil, .traitBold, .traitBold) {
            return boldFont
        }
        return base
    }

    private static func drawText(
        cg: CGContext,
        _ text: String,
        in rect: CGRect,
        fontSize: CGFloat,
        bold: Bool = false,
        color: CGColor,
        alignment: CTTextAlignment = .left,
        lines: Int = 1
    ) {
        guard !text.isEmpty, rect.width > 1, rect.height > 1 else { return }
        let font = makeCTFont(size: fontSize, bold: bold)
        var align = alignment
        var lineBreak: CTLineBreakMode = (lines > 1) ? .byWordWrapping : .byTruncatingTail
        let paragraphStyle = withUnsafePointer(to: &align) { alignPtr in
            withUnsafePointer(to: &lineBreak) { breakPtr in
                var settings = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPtr),
                    CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: breakPtr),
                ]
                return CTParagraphStyleCreate(&settings, settings.count)
            }
        }
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr as CFAttributedString)

        cg.saveGState()
        cg.translateBy(x: rect.minX, y: rect.maxY)
        cg.scaleBy(x: 1.0, y: -1.0)
        let localRect = CGRect(x: 0, y: 0, width: rect.width, height: rect.height)
        let path = CGPath(rect: localRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, cg)
        cg.restoreGState()
    }

    private static func drawManeuverArrow(in cg: CGContext, rect: CGRect, action: String, color: CGColor) {
        cg.saveGState()
        cg.setStrokeColor(color)
        cg.setFillColor(color)
        cg.setLineWidth(max(4, rect.width * 0.11))
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        let cx = rect.midX
        let cy = rect.midY
        let r = min(rect.width, rect.height) * 0.36
        let upper = action.uppercased()
        if upper.contains("SLIGHT_LEFT") || upper.contains("左前") {
            cg.move(to: CGPoint(x: cx + r * 0.35, y: cy + r))
            cg.addLine(to: CGPoint(x: cx - r * 0.55, y: cy - r * 0.75))
            cg.strokePath()
            cg.move(to: CGPoint(x: cx - r * 0.65, y: cy - r * 0.10))
            cg.addLine(to: CGPoint(x: cx - r * 0.55, y: cy - r * 0.75))
            cg.addLine(to: CGPoint(x: cx + r * 0.10, y: cy - r * 0.60))
            cg.strokePath()
        } else if upper.contains("SLIGHT_RIGHT") || upper.contains("右前") {
            cg.move(to: CGPoint(x: cx - r * 0.35, y: cy + r))
            cg.addLine(to: CGPoint(x: cx + r * 0.55, y: cy - r * 0.75))
            cg.strokePath()
            cg.move(to: CGPoint(x: cx - r * 0.10, y: cy - r * 0.60))
            cg.addLine(to: CGPoint(x: cx + r * 0.55, y: cy - r * 0.75))
            cg.addLine(to: CGPoint(x: cx + r * 0.65, y: cy - r * 0.10))
            cg.strokePath()
        } else if upper.contains("LEFT") || upper.contains("左转") {
            cg.move(to: CGPoint(x: cx + r * 0.2, y: cy + r))
            cg.addLine(to: CGPoint(x: cx + r * 0.2, y: cy - r * 0.1))
            cg.addLine(to: CGPoint(x: cx - r, y: cy - r * 0.1))
            cg.strokePath()
            cg.move(to: CGPoint(x: cx - r * 0.5, y: cy - r * 0.6))
            cg.addLine(to: CGPoint(x: cx - r, y: cy - r * 0.1))
            cg.addLine(to: CGPoint(x: cx - r * 0.5, y: cy + r * 0.4))
            cg.strokePath()
        } else if upper.contains("RIGHT") || upper.contains("右转") {
            cg.move(to: CGPoint(x: cx - r * 0.2, y: cy + r))
            cg.addLine(to: CGPoint(x: cx - r * 0.2, y: cy - r * 0.1))
            cg.addLine(to: CGPoint(x: cx + r, y: cy - r * 0.1))
            cg.strokePath()
            cg.move(to: CGPoint(x: cx + r * 0.5, y: cy - r * 0.6))
            cg.addLine(to: CGPoint(x: cx + r, y: cy - r * 0.1))
            cg.addLine(to: CGPoint(x: cx + r * 0.5, y: cy + r * 0.4))
            cg.strokePath()
        } else if upper.contains("TURN") || upper.contains("UTURN") || upper.contains("掉头") {
            cg.move(to: CGPoint(x: cx + r * 0.5, y: cy + r))
            cg.addLine(to: CGPoint(x: cx + r * 0.5, y: cy - r * 0.2))
            cg.addArc(center: CGPoint(x: cx, y: cy - r * 0.2), radius: r * 0.5, startAngle: 0, endAngle: .pi, clockwise: true)
            cg.addLine(to: CGPoint(x: cx - r * 0.5, y: cy + r * 0.6))
            cg.strokePath()
            cg.move(to: CGPoint(x: cx - r * 0.9, y: cy + r * 0.2))
            cg.addLine(to: CGPoint(x: cx - r * 0.5, y: cy + r * 0.6))
            cg.addLine(to: CGPoint(x: cx - r * 0.1, y: cy + r * 0.2))
            cg.strokePath()
        } else {
            cg.move(to: CGPoint(x: cx, y: cy + r))
            cg.addLine(to: CGPoint(x: cx, y: cy - r))
            cg.strokePath()
            cg.move(to: CGPoint(x: cx - r * 0.55, y: cy - r * 0.4))
            cg.addLine(to: CGPoint(x: cx, y: cy - r))
            cg.addLine(to: CGPoint(x: cx + r * 0.55, y: cy - r * 0.4))
            cg.strokePath()
        }
        cg.restoreGState()
    }

    private func startFramePumpLocked() {
        framePumpTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // 150ms 顺滑刷新节拍：仅在位置/航向/截图/分钟变动时绘制编码；静止时由 0x72 空帧保活，绝不塞过期关键帧或空转爆队
        timer.schedule(deadline: .now() + .milliseconds(150), repeating: .milliseconds(150))
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let df = DateFormatter()
            df.dateFormat = "HH:mm"
            let nowClock = df.string(from: Date())
            if self.frameDirty || nowClock != self.lastClockText || self.lastPixelBuffer == nil {
                self.lastPumpKeepaliveAt = now
                self.drawAndPushFrameLocked(forceKeyFrame: self.forceNextKeyFrame || self.waitingForIDR || self.lastKeyframe == nil)
            } else if now - self.lastPumpKeepaliveAt >= 0.45 {
                self.lastPumpKeepaliveAt = now
                if !self.isAppInBackground && self.renderStyle != "vector" && self.mapEngine == "amap" {
                    self.requestMapSnapshotLocked(force: false)
                }
            }
        }
        timer.resume()
        framePumpTimer = timer
    }

    // MARK: - CVPixelBuffer & VideoToolbox H.264 编码（支持锁屏/解锁后会话失效自动重建）

    private func acquirePixelBufferLocked(width: Int, height: Int) -> CVPixelBuffer? {
        guard width >= 16, height >= 16 else { return nil }
        if pixelPool == nil || poolWidth != width || poolHeight != height {
            pixelPool = nil
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
            ]
            var pool: CVPixelBufferPool?
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess {
                pixelPool = pool
                poolWidth = width
                poolHeight = height
            }
        }
        guard let pool = pixelPool else { return nil }
        var dest: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dest) == kCVReturnSuccess, let dest else { return nil }
        CVBufferSetAttachment(dest, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(dest, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(dest, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return dest
    }

    private func createEncoderLocked(config: CastWire.CaptureConfig) {
        guard config.encoder == Int32(CastWire.codecAVC) else { return }
        if let old = encoder {
            VTCompressionSessionInvalidate(old)
            encoder = nil
        }
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(config.width),
            height: Int32(config.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: offscreenNavCastOutput,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            appendLog("H.264 编码器初始化失败 (\(status))")
            return
        }
        let quality = ProjectionSettingsStore.currentQualitySnapshot()
        let fps = max(15, min(60, quality.fpsCap))
        let bitrateBps = max(800_000, min(6_000_000, quality.bitrateBps))
        maxQueueDepth = 4
        let bytesPerSecLimit = max(120_000, bitrateBps / 8)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: bytesPerSecLimit), NSNumber(value: 1)] as CFArray)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            return
        }
        encoder = session
    }

    private func encodePixelBufferLocked(_ buffer: CVPixelBuffer, forceKeyFrame: Bool, allowRetry: Bool = true) {
        if encoder == nil, let cfg = config {
            createEncoderLocked(config: cfg)
        }
        guard let encoder else { return }
        let needKey = forceKeyFrame || forceNextKeyFrame || waitingForIDR
        if needKey { forceNextKeyFrame = false }
        let pts = CMTime(seconds: CFAbsoluteTimeGetCurrent(), preferredTimescale: 90_000)
        let props: CFDictionary? = needKey ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary) : nil
        let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid, frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status != noErr {
            let now = CFAbsoluteTimeGetCurrent()
            if allowRetry, let cfg = config, now - lastEncoderRebuildAt >= 0.8 {
                lastEncoderRebuildAt = now
                appendLog("锁屏/切换导致编码会话失效 (\(status))，正在自动重建 H.264 编码器")
                createEncoderLocked(config: cfg)
                encodePixelBufferLocked(buffer, forceKeyFrame: true, allowRetry: false)
            }
        }
    }

    fileprivate func handleEncoderCallbackError(_ status: OSStatus) {
        queue.async { [weak self] in
            guard let self, self.isRunning, let cfg = self.config else { return }
            let now = CFAbsoluteTimeGetCurrent()
            guard now - self.lastEncoderRebuildAt >= 1.5 else { return }
            self.lastEncoderRebuildAt = now
            self.appendLog("H.264 编码回调异常 (\(status))，已自动重建")
            self.createEncoderLocked(config: cfg)
            if let buf = self.lastPixelBuffer {
                self.encodePixelBufferLocked(buf, forceKeyFrame: true, allowRetry: false)
            }
        }
    }

    fileprivate func encodedFrame(_ sample: CMSampleBuffer) {
        queue.async { [weak self] in
            guard let self, self.mediaStarted, CMSampleBufferDataIsReady(sample) else { return }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var total = 0
            var lengthAtOffset = 0
            var pointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &total, dataPointerOut: &pointer) == noErr, let pointer else { return }
            var rawAnnexB = Data()
            var hasAUD = false
            let bytes = UnsafeRawBufferPointer(start: pointer, count: total)
            var offset = 0
            while offset + 4 <= total {
                let b0 = UInt32(bytes[offset])
                let b1 = UInt32(bytes[offset + 1])
                let b2 = UInt32(bytes[offset + 2])
                let b3 = UInt32(bytes[offset + 3])
                let uLen = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
                offset += 4
                guard uLen > 0, uLen <= UInt32(total - offset) else { return }
                let length = Int(uLen)
                if (bytes[offset] & 0x1F) == 9 { hasAUD = true }
                rawAnnexB.append(contentsOf: [0, 0, 0, 1])
                rawAnnexB.append(contentsOf: bytes[offset..<(offset + length)])
                offset += length
            }
            guard !rawAnnexB.isEmpty else { return }
            var isKey = false
            var psData = Data()
            if let desc = CMSampleBufferGetFormatDescription(sample), CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_H264 {
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
                    isKey = true
                    psData = self.parameterSetsData(desc)
                }
            }
            var output = Data()
            if !hasAUD { output.append(Self.audNAL) }
            if isKey { output.append(psData) }
            output.append(rawAnnexB)
            if isKey {
                self.waitingForIDR = false
                self.lastKeyframe = output
            } else if self.waitingForIDR {
                self.forceNextKeyFrame = true
                return
            }
            if self.frameQueue.count >= self.maxQueueDepth {
                self.frameQueue.removeAll(keepingCapacity: true)
                if isKey {
                    self.frameQueue.append((data: output, isKey: true))
                } else {
                    self.waitingForIDR = true
                    self.forceNextKeyFrame = true
                    return
                }
            } else {
                self.frameQueue.append((data: output, isKey: isKey))
            }
            if !self.loggedFirstFrame {
                self.loggedFirstFrame = true
                self.appendLog("导航首帧 H.264 编码完成 (\(output.count) B)")
            }
            self.flushPendingDataPullLocked()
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

    // MARK: - 极核 PXC / CastWire 协议栈（监听 10922/10711/10710 + 10921/10920，主动探测 10930）

    private func startListenersLocked() {
        let endpoints = [
            (CastWire.portControl, "control"),
            (CastWire.portIosMedia, "media-ios"),
            (CastWire.portIosData, "data-ios"),
            (CastWire.portMedia, "media"),
            (CastWire.portData, "data"),
        ]
        let params = ZeehoCastNetHelper.makeVehicleWifiTCPParameters()
        for (port, name) in endpoints {
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)),
                  let listener = try? NWListener(using: params, on: nwPort) else {
                appendLog("TCP 端口 \(port) 监听失败")
                continue
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.acceptLocked(conn, channel: name)
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let err) = state {
                    self?.appendLog("端口 \(port) 状态异常: \(err.localizedDescription)")
                }
            }
            listener.start(queue: queue)
            listeners.append(listener)
        }
    }

    private func startAnnouncementProbeLocked() {
        announcementTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(2500))
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, self.connections.isEmpty else { return }
            self.sendAnnouncementProbeOnceLocked()
        }
        timer.resume()
        announcementTimer = timer
    }

    private func sendAnnouncementProbeOnceLocked() {
        let targets = ZeehoCastNetHelper.candidateGatewayIPs(override: nil)
        let body = (try? JSONSerialization.data(withJSONObject: ["phoneType": "iOS", "packageName": "io.github.Tam.zeehocoui"])) ?? Data()
        guard let packet = try? CastWire.ControlFrame(type: CastWire.statusProbeRequest, code: 0, body: body).encoded(),
              let port = NWEndpoint.Port(rawValue: UInt16(CastWire.portStatus)) else { return }
        let probeParams = ZeehoCastNetHelper.makeVehicleWifiTCPParameters()
        for host in targets {
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: probeParams)
            conn.stateUpdateHandler = { [weak self, weak conn] state in
                switch state {
                case .ready:
                    conn?.send(content: packet, completion: .contentProcessed { _ in
                        conn?.receive(minimumIncompleteLength: 16, maximumLength: 256) { data, _, _, _ in
                            if let data, !data.isEmpty {
                                self?.appendLog("极核仪表 \(host):10930 探针已应答，等待回连")
                            }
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

    private func acceptLocked(_ connection: NWConnection, channel: String) {
        if channel == "media" || channel == "media-ios" {
            if let old = mediaConnection, old !== connection { detachConnectionLocked(old, channel: channel) }
            mediaConnection = connection
        } else if channel == "data" || channel == "data-ios" {
            if let old = pendingDataConnection, old !== connection { detachConnectionLocked(old, channel: channel) }
            pendingDataConnection = connection
            pendingDataPulls = 0
            sentFirstFrame = false
        }
        connections.append(connection)
        if channel == "control" { controlConnection = connection }
        stateLock.lock(); _vehicleConnected = true; stateLock.unlock()
        appendLog("车机已接入 \(channel) 通道")
        connection.start(queue: queue)
        receiveLocked(connection, channel: channel, buffer: Data())
    }

    private func detachConnectionLocked(_ connection: NWConnection, channel: String) {
        let key = ObjectIdentifier(connection)
        keepaliveTimers.removeValue(forKey: key)?.cancel()
        connection.cancel()
        connections.removeAll { $0 === connection }
        if controlConnection === connection {
            controlConnection = nil
            reverseStarted = false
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
            stateLock.lock(); _vehicleConnected = false; stateLock.unlock()
            mediaStarted = false
            sentFirstFrame = false
            appendLog("车机 \(channel) 通道已断开，等待重新接入")
        }
    }

    private func receiveLocked(_ connection: NWConnection, channel: String, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = buffer
            if let chunk, !chunk.isEmpty { bytes.append(chunk) }
            if error != nil {
                self.detachConnectionLocked(connection, channel: channel)
                return
            }
            do {
                while !bytes.isEmpty {
                    let consumed = try self.consumeLocked(bytes, connection: connection, channel: channel)
                    guard consumed > 0 else { break }
                    // 重新归零 Data.startIndex，彻底修复第二帧起 navReadI32LE/CastWire 下标越界闪退！
                    bytes = Data(bytes.dropFirst(consumed))
                }
                if complete {
                    self.detachConnectionLocked(connection, channel: channel)
                    return
                }
                self.receiveLocked(connection, channel: channel, buffer: bytes)
            } catch {
                self.appendLog("车机协议帧异常 (\(channel)): \(error.localizedDescription)")
                self.detachConnectionLocked(connection, channel: channel)
            }
        }
    }

    private func consumeLocked(_ bytes: Data, connection: NWConnection, channel: String) throws -> Int {
        if channel == "control" {
            guard bytes.count >= CastWire.controlHeader else { return 0 }
            let count = Int(bytes.navReadI32LE(at: 4))
            guard count >= CastWire.controlMin, count <= CastWire.controlMax else { throw CastWire.CodecError.invalidControlLength(count) }
            guard bytes.count >= count else { return 0 }
            guard let request = try CastWire.decodeControlFrame(bytes) else { return count }
            switch request.type {
            case CastWire.msgPing, CastWire.msgAck, CastWire.msgInfoA, CastWire.msgInfoB, CastWire.msgQuerySpeed, CastWire.msgRunningLog, 0x00010740, 0x00010040:
                try sendLocked(CastWire.ControlFrame(type: request.type + 1, code: request.code), on: connection)
                if request.type == CastWire.msgInfoB {
                    if !reverseStarted {
                        reverseStarted = true
                        let stateBody = (try? JSONSerialization.data(withJSONObject: ["state": 0, "msg": ""])) ?? Data()
                        try sendLocked(CastWire.ControlFrame(type: CastWire.msgSessionState, code: 1, body: stateBody), on: connection)
                        let dispRot: [String: Any] = ["displayRotation": 0, "width": min(canvasWidth, canvasHeight), "height": max(canvasWidth, canvasHeight), "enableAccessibility": false, "enableAOAHid": false, "mode": 2]
                        if let d = try? JSONSerialization.data(withJSONObject: dispRot) {
                            try sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayConfigRotated, code: 2, body: d), on: connection)
                        }
                        let dispMain: [String: Any] = ["displayRotation": 1, "width": canvasWidth, "height": canvasHeight, "enableAccessibility": false, "enableAOAHid": false, "mode": 1]
                        if let d = try? JSONSerialization.data(withJSONObject: dispMain) {
                            try sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayConfig, code: 3, body: d), on: connection)
                        }
                        announcedDisplayWidth = canvasWidth
                        announcedDisplayHeight = canvasHeight
                        try sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayReset, code: 4), on: connection)
                        if let d = try? JSONSerialization.data(withJSONObject: ["isMaskVisible": false]) {
                            try sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayMask, code: 5, body: d), on: connection)
                        }
                    }
                    try sendLocked(CastWire.ControlFrame(type: CastWire.msgMirrorControl, code: 6, body: Data("{\"control\":1}".utf8)), on: connection)
                    startKeepaliveLocked(on: connection)
                }
            case CastWire.msgClientInfoRequest:
                if let reply = phoneInfoReplyLocked(for: request.body) {
                    try sendLocked(CastWire.ControlFrame(type: CastWire.msgClientInfo, code: request.code, body: reply), on: connection)
                    appendLog("车机身份握手完成")
                }
            case 0x00010450:
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let offsetMs = Int64(TimeZone.current.secondsFromGMT()) * 1000
                let payload: [String: Any] = ["time": nowMs, "currentTime": nowMs + offsetMs, "currentTimeZone": TimeZone.current.identifier]
                if let data = try? JSONSerialization.data(withJSONObject: payload) {
                    try sendLocked(CastWire.ControlFrame(type: request.type + 1, code: request.code, body: data), on: connection)
                }
            case CastWire.msgSerialCheck:
                try sendLocked(CastWire.ControlFrame(type: CastWire.msgSerialAck, code: request.code), on: connection)
            case CastWire.msgButtonEvent, CastWire.msgSwitchFront:
                try sendLocked(CastWire.ControlFrame(type: request.type + 1, code: request.code), on: connection)
            default: break
            }
            return count
        }
        guard bytes.count >= CastWire.mediaHeader else { return 0 }
        let bodyLength = Int(bytes.navReadU16LE(at: 2))
        let count = CastWire.mediaHeader + bodyLength
        guard bytes.count >= count else { return 0 }
        guard let request = try CastWire.decodeMediaFrame(bytes) else { return count }
        if channel == "media" || channel == "media-ios" {
            try handleMediaLocked(request, connection: connection, iosMode: channel == "media-ios")
            return count
        }
        if request.command == CastWire.cmdPullFrame {
            if channel == "data-ios" { isIosMediaMode = true }
            pendingDataConnection = connection
            pendingDataPulls += 1
            flushPendingDataPullLocked()
        }
        return count
    }

    private func handleMediaLocked(_ request: CastWire.MediaFrame, connection: NWConnection, iosMode: Bool) throws {
        switch request.command {
        case CastWire.cmdConfigure:
            let parsed = try CastWire.CaptureConfig.parse(request.body)
            let effW = max(64, min(3840, (parsed.width / 2) * 2))
            let rawH = (iosMode && parsed.width == 1024 && (parsed.height == 480 || parsed.height == 488)) ? 600 : parsed.height
            let effH = max(64, min(2160, (rawH / 2) * 2))
            let qualitySnap = ProjectionSettingsStore.currentQualitySnapshot()
            let effFps = Int32(max(15, min(60, qualitySnap.fpsCap)))
            let effBitrate = Int32(max(800_000, min(6_000_000, qualitySnap.bitrateBps)))
            let effExtended = iosMode ? false : (request.body.count == CastWire.captureConfigMinBytes && parsed.extended)
            let next = CastWire.CaptureConfig(width: effW, height: effH, fps: effFps, encoder: Int32(CastWire.codecAVC), bitrate: effBitrate, extended: effExtended)
            config = next
            isIosMediaMode = iosMode
            frameQueue.removeAll(keepingCapacity: true)
            waitingForIDR = true
            forceNextKeyFrame = true
            lastKeyframe = nil
            loggedFirstFrame = false
            sentFirstFrame = false
            mediaStarted = false
            frameIndex = 0
            canvasWidth = effW
            canvasHeight = effH
            // 若车机实际协商出的画幅与握手阶段声明不同，立即同步更新显示容器尺寸，彻底杜绝上下/左右黑边
            if let ctrl = controlConnection, (announcedDisplayWidth != effW || announcedDisplayHeight != effH) {
                announcedDisplayWidth = effW
                announcedDisplayHeight = effH
                let dispMain: [String: Any] = ["displayRotation": 1, "width": effW, "height": effH, "enableAccessibility": false, "enableAOAHid": false, "mode": 1]
                if let d = try? JSONSerialization.data(withJSONObject: dispMain) {
                    try? sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayConfig, code: 7, body: d), on: ctrl)
                    try? sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayReset, code: 8), on: ctrl)
                }
            }
            createEncoderLocked(config: next)
            appendLog("车机协商画幅 \(effW)x\(effH) @ \(effFps)fps · \(effBitrate / 1000)kbps (\(iosMode ? "iOS" : "CastWire"))")
            let fullReply = CastWire.CaptureConfig.encoderReply(codec: Int32(CastWire.codecAVC), width: next.width, height: next.height, extendedAck: next.extended)
            let response = next.extended ? fullReply : fullReply.prefix(8)
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdConfigureAck, serial: request.serial, body: Data(response)).encoded(), on: connection)
            requestMapSnapshotLocked(force: true)
            drawAndPushFrameLocked(forceKeyFrame: true)
        case CastWire.cmdHeartbeatA:
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdHeartbeatAReply, serial: request.serial, body: CastWire.heartbeatReply).encoded(), on: connection)
        case CastWire.cmdHeartbeatB:
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdHeartbeatBReply, serial: request.serial).encoded(), on: connection)
        case CastWire.cmdViewConfig:
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdViewConfigReply, serial: request.serial, body: Data(CastWire.viewConfigReplyJSON.utf8)).encoded(), on: connection)
        case CastWire.cmdStart:
            guard config != nil, encoder != nil else { return }
            mediaStarted = true
            waitingForIDR = true
            forceNextKeyFrame = true
            frameQueue.removeAll(keepingCapacity: true)
            appendLog("车机开始拉取导航视频流")
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdStartAck, serial: request.serial).encoded(), on: connection)
            if let buf = lastPixelBuffer {
                encodePixelBufferLocked(buf, forceKeyFrame: true)
            } else {
                drawAndPushFrameLocked(forceKeyFrame: true)
            }
            flushPendingDataPullLocked()
        case CastWire.cmdScreenEvent:
            break
        default:
            try sendLocked(CastWire.MediaFrame(command: 0x7F02, serial: request.serial).encoded(), on: connection)
        }
    }

    private func scheduleNavPullIdleKeepaliveLocked() {
        guard mediaStarted, pendingDataPulls > 0, frameQueue.isEmpty, pendingDataConnection != nil else {
            pullIdleTimer?.cancel()
            pullIdleTimer = nil
            return
        }
        guard pullIdleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pullIdleTimer?.cancel()
            self.pullIdleTimer = nil
            guard self.mediaStarted, self.pendingDataPulls > 0, self.frameQueue.isEmpty, let conn = self.pendingDataConnection else { return }
            if !self.sentFirstFrame, let buf = self.lastPixelBuffer {
                self.encodePixelBufferLocked(buf, forceKeyFrame: true)
            }
            self.pendingDataPulls -= 1
            conn.send(content: Data([0, 0, 0, 0]), completion: .contentProcessed { _ in })
            if self.pendingDataPulls > 0 {
                self.scheduleNavPullIdleKeepaliveLocked()
            }
        }
        timer.resume()
        pullIdleTimer = timer
    }

    private func flushPendingDataPullLocked() {
        guard mediaStarted, let connection = pendingDataConnection else { return }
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
                connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                    self?.appendLog(error == nil ? "导航首帧已投送至仪表 (\(byteCount) B)" : "导航帧发送失败")
                })
            } else {
                connection.send(content: payload, completion: .contentProcessed { _ in })
            }
        }
        if pendingDataPulls > 0 && frameQueue.isEmpty {
            scheduleNavPullIdleKeepaliveLocked()
        }
    }

    private func startKeepaliveLocked(on connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        keepaliveTimers.removeValue(forKey: key)?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection, self.controlConnection === connection else { return }
            let seq = self.nextKeepaliveCode
            self.nextKeepaliveCode &+= 1
            try? self.sendLocked(CastWire.ControlFrame(type: CastWire.msgPing, code: seq), on: connection)
        }
        timer.resume()
        keepaliveTimers[key] = timer
    }

    private func sendLocked(_ frame: CastWire.ControlFrame, on connection: NWConnection) throws { try sendLocked(frame.encoded(), on: connection) }
    private func sendLocked(_ data: Data, on connection: NWConnection) throws { connection.send(content: data, completion: .contentProcessed { _ in }) }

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

    private func phoneInfoReplyLocked(for body: Data) -> Data? {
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
            "versionCode": Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 105,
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

    private func stopLocked() {
        pullIdleTimer?.cancel()
        pullIdleTimer = nil
        framePumpTimer?.cancel()
        framePumpTimer = nil
        announcementTimer?.cancel()
        announcementTimer = nil
        cancelMapSnapshotLocked()
        if let ctrl = controlConnection {
            try? sendLocked(CastWire.ControlFrame(type: CastWire.msgMirrorControl, code: Int32(bitPattern: UInt32.max), body: Data("{\"control\":0}".utf8)), on: ctrl)
        }
        controlConnection = nil
        mediaConnection = nil
        reverseStarted = false
        isIosMediaMode = false
        keepaliveTimers.values.forEach { $0.cancel() }
        keepaliveTimers.removeAll()
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        connections.forEach { $0.cancel() }
        connections.removeAll()
        if let encoder {
            VTCompressionSessionInvalidate(encoder)
            self.encoder = nil
        }
        pixelPool = nil
        poolWidth = 0
        poolHeight = 0
        config = nil
        lastSnapshot = nil
        lastAmapImage = nil
        lastAmapCapturedAt = 0
        lastSnapshotOrigin = nil
        lastTilePrefetchAt = 0
        announcedDisplayWidth = 0
        announcedDisplayHeight = 0
        lastPixelBuffer = nil
        pendingDataConnection = nil
        pendingDataPulls = 0
        frameQueue.removeAll(keepingCapacity: false)
        waitingForIDR = true
        forceNextKeyFrame = true
        lastKeyframe = nil
        loggedFirstFrame = false
        sentFirstFrame = false
        mediaStarted = false
        frameIndex = 0
        cpuMapTiles.clearPending()
        stateLock.lock()
        _running = false
        _vehicleConnected = false
        _latestPreviewImage = nil
        stateLock.unlock()
    }
}

/// 100% 纯 CPU 高德 GCJ-02 512px 高清街道地图瓦片下载与内存+磁盘二级缓存器（零 UIKit/Metal，锁屏全天候高清晰绘路）
private final class OffscreenCpuMapTileStore {
    private struct TileKey: Hashable {
        let z: Int
        let x: Int
        let y: Int
        let dark: Bool
    }

    var onTileReady: (() -> Void)?

    private let lock = NSLock()
    private var cache: [TileKey: CGImage] = [:]
    private var lruOrder: [TileKey] = []
    private var inFlight: Set<TileKey> = []
    private var failedAt: [TileKey: CFAbsoluteTime] = [:]
    private let maxCachedTiles = 128
    private var notifyScheduled = false

    private let diskCacheDir: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("ZeehoNavTilesV2", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6.0
        cfg.timeoutIntervalForResource = 12.0
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.allowsCellularAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        cfg.allowsExpensiveNetworkAccess = true
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: cfg)
    }()

    func tileOrFetch(z: Int, x: Int, y: Int, dark: Bool) -> CGImage? {
        let key = TileKey(z: z, x: x, y: y, dark: dark)
        lock.lock()
        if let hit = cache[key] {
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
            lruOrder.append(key)
            lock.unlock()
            return hit
        }
        let now = CFAbsoluteTimeGetCurrent()
        if inFlight.contains(key) {
            lock.unlock()
            return nil
        }
        if let lastFail = failedAt[key], now - lastFail < 6.0 {
            lock.unlock()
            return nil
        }
        inFlight.insert(key)
        lock.unlock()

        // 优先秒读本地磁盘缓存（锁屏/车机无公网热点瞬间出清晰地图）
        if let diskData = readRawFromDisk(z: z, x: x, y: y) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                if let decoded = Self.decodeAndStyleTile(data: diskData, dark: key.dark) {
                    self.storeTile(decoded, for: key)
                } else {
                    self.fetchTile(key: key, fallback: false)
                }
            }
            return nil
        }

        fetchTile(key: key, fallback: false)
        return nil
    }

    func clearPending() {
        lock.lock()
        inFlight.removeAll()
        failedAt.removeAll()
        lock.unlock()
    }

    private func diskFileURL(z: Int, x: Int, y: Int) -> URL? {
        diskCacheDir?.appendingPathComponent("t_\(z)_\(x)_\(y).png", isDirectory: false)
    }

    private func readRawFromDisk(z: Int, x: Int, y: Int) -> Data? {
        guard let url = diskFileURL(z: z, x: x, y: y),
              let data = try? Data(contentsOf: url),
              data.count > 120 else { return nil }
        return data
    }

    private func writeRawToDisk(_ data: Data, z: Int, x: Int, y: Int) {
        guard let url = diskFileURL(z: z, x: x, y: y) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func fetchTile(key: TileKey, fallback: Bool) {
        let hostIdx = ((key.x &+ key.y) & 3) + 1
        let urlString: String
        if !fallback {
            // 高德 GCJ-02 512px 高清中文街道瓦片（道路边界清晰、中文路名锐利、与导航坐标 1:1 对齐）
            urlString = "https://webrd0\(hostIdx).is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=2&style=8&x=\(key.x)&y=\(key.y)&z=\(key.z)"
        } else {
            urlString = "https://wprd0\(hostIdx).is.autonavi.com/appmaptile?x=\(key.x)&y=\(key.y)&z=\(key.z)&lang=zh_cn&size=1&scl=1&style=7"
        }
        guard let url = URL(string: urlString) else {
            markFailed(key)
            return
        }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            let httpOK = (response as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
            if error == nil, httpOK, let data, data.count > 120,
               let decoded = Self.decodeAndStyleTile(data: data, dark: key.dark) {
                self.writeRawToDisk(data, z: key.z, x: key.x, y: key.y)
                self.storeTile(decoded, for: key)
            } else if !fallback {
                self.fetchTile(key: key, fallback: true)
            } else {
                self.markFailed(key)
            }
        }
        task.resume()
    }

    private func markFailed(_ key: TileKey) {
        lock.lock()
        inFlight.remove(key)
        failedAt[key] = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    private func storeTile(_ image: CGImage, for key: TileKey) {
        var shouldNotify = false
        lock.lock()
        inFlight.remove(key)
        failedAt.removeValue(forKey: key)
        cache[key] = image
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)
        while lruOrder.count > maxCachedTiles {
            let evicted = lruOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        if !notifyScheduled {
            notifyScheduled = true
            shouldNotify = true
        }
        lock.unlock()

        if shouldNotify {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(55)) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.notifyScheduled = false
                let cb = self.onTileReady
                self.lock.unlock()
                cb?()
            }
        }
    }

    /// 纯 CPU ImageIO 高清解码（保留 512px 路名锐度）+ 连续平滑车规深色着色（彻底消除紫红公园与道路锯齿黑边）
    private static func decodeAndStyleTile(data: Data, dark: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        guard dark else { return raw }

        let side = min(512, max(256, raw.width))
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: side * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        return pixels.withUnsafeMutableBytes { rawBuf -> CGImage? in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: side,
                    height: side,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return raw }
            ctx.interpolationQuality = .high
            ctx.draw(raw, in: CGRect(x: 0, y: 0, width: side, height: side))

            let ptr = base.assumingMemoryBound(to: UInt8.self)
            let count = side * side * 4
            var i = 0
            while i < count {
                let r = Int(ptr[i])
                let g = Int(ptr[i + 1])
                let b = Int(ptr[i + 2])
                let maxC = max(r, max(g, b))
                let minC = min(r, min(g, b))
                let chroma = maxC - minC
                let lum = (r * 77 + g * 150 + b * 29) >> 8

                var outR: Int
                var outG: Int
                var outB: Int

                if chroma >= 22 && b > r + 14 && b >= g {
                    // 河流/湖泊水系 -> 沉稳深海蓝
                    outR = 16 + (b - 150) / 14
                    outG = 40 + (b - 150) / 10
                    outB = 72 + (b - 150) / 8
                } else if chroma >= 14 && g >= r + 6 && g >= b + 4 && lum > 155 {
                    // 公园/绿化带 -> 自然深森绿（彻底根治反相紫红色！）
                    outR = 22
                    outG = 48
                    outB = 38
                } else if chroma >= 38 && r > 185 && g > 125 && b < 170 {
                    // 高速路/城市主干道（黄/橙色）-> 醒目清晰车规暖琥珀金
                    let boost = min(255, max(0, lum))
                    outR = 132 + (boost * 92) / 255
                    outG = 96 + (boost * 70) / 255
                    outB = 38 + (boost * 26) / 255
                } else if chroma >= 45 && r > 185 && g < 145 && b < 145 {
                    // 红色标记/环线 -> 清晰暖红
                    outR = 198
                    outG = 78
                    outB = 78
                } else {
                    // 连续平滑车规暗夜高对比灰阶映射：
                    // · 白色城市道路 (lum 242..255) -> 平滑提亮为高清晰冷灰蓝道路带 (#687C9B)，零锯齿黑边，户外强光下一样清晰
                    // · 建筑与街区底面 (lum 195..241) -> 沉稳深炭蓝底面 (#161D28 ~ #222B3A)，拉开与道路的亮度反差
                    // · 深色中文路名与标注 (lum 0..194) -> 锐利亮白字体 (#EEF4FC)
                    if lum >= 242 {
                        let t = min(13, lum - 242) // 0...13 平滑过渡，无锯齿
                        outR = 40 + (t * 64) / 13
                        outG = 50 + (t * 74) / 13
                        outB = 66 + (t * 89) / 13
                    } else if lum >= 195 {
                        // 街区/建筑/道路抗锯齿过渡区
                        let t = lum - 195 // 0...46
                        outR = 22 + (t * 14) / 47
                        outG = 29 + (t * 16) / 47
                        outB = 40 + (t * 20) / 47
                    } else {
                        // 道路中文名称、箭头与轮廓深色像素 -> 反相高对比纯亮白
                        let inv = 195 - lum // 0...195
                        outR = 34 + (inv * 206) / 195
                        outG = 42 + (inv * 204) / 195
                        outB = 54 + (inv * 200) / 195
                    }
                }

                ptr[i] = UInt8(max(0, min(255, outR)))
                ptr[i + 1] = UInt8(max(0, min(255, outG)))
                ptr[i + 2] = UInt8(max(0, min(255, outB)))
                ptr[i + 3] = 255
                i += 4
            }
            return ctx.makeImage() ?? raw
        }
    }
}

// MARK: - 极核仪表 CarPlay 投屏与 AE3 Pro 左车把物理按键桥接器（10930 自动握手 + 10922/10711/10710 直通 H.264 + 车把按键映射）

final class ZeehoCarPlayInstrumentBridge {
    static let shared = ZeehoCarPlayInstrumentBridge()

    private let queue = DispatchQueue(label: "io.github.Tam.zeehocoui.carplay-instrument", qos: .userInitiated)
    private let stateLock = NSLock()
    private let phoneUUID = UUID().uuidString

    private var _running = false
    private var _vehicleConnected = false

    private var targetWidth = 1024
    private var targetHeight = 600
    private var targetIPOverride: String?
    private var onLog: ((String) -> Void)?
    private var onConnectionState: ((Bool, String) -> Void)?
    private var onKeyframeRequested: (() -> Void)?
    private var keyTranslator: ZeehoHandlebarKeyTranslator?

    private var listeners: [NWListener] = []
    private var connections: [NWConnection] = []
    private var controlConnection: NWConnection?
    private var mediaConnection: NWConnection?
    private var keepaliveTimers: [ObjectIdentifier: DispatchSourceTimer] = [:]
    private var nextKeepaliveCode: Int32 = 10
    private var pullIdleTimer: DispatchSourceTimer?
    private var announcementTimer: DispatchSourceTimer?
    private var reverseStarted = false
    private var isIosMediaMode = true
    private var mediaStarted = false
    private var configured = false
    private var useExtendedFrame = false
    private var frameIndex: Int32 = 0

    private var rsaPrivateKey: SecKey?
    private var rsaPublicKeySPKI: Data?

    private var pendingDataConnection: NWConnection?
    private var pendingDataPulls = 0
    private var cachedSps: Data?
    private var cachedPps: Data?
    private var frameQueue: [(data: Data, isKey: Bool)] = []
    private var waitingForIDR = true
    private var forceNextKeyFrame = true
    private var lastEncodedKeyframe: Data?
    private var sentFirstFrame = false
    private var hasReceivedCarPlayVideo = false
    private static let audNAL = Data([0, 0, 0, 1, 9, 0x10])
    private var outputWidth = 1024
    private var outputHeight = 600
    private var configuredBitrateBps = 1_750_000
    private var configuredFpsCap = 30
    private var configuredRoute = "auto" // "auto" | "passthrough" | "reencode"
    private var currentBufferDepth = 12
    private var adaptiveBufferEnabled = true
    private var handlebarMode = "carPlay" // "carPlay" | "music"
    private var isAppInBackground = false
    private var fallbackToPassthrough = false
    private var sessionStartedAt: CFAbsoluteTime = 0
    private var sessionHadJump = false
    private var lastAcceptedFrameAt: CFAbsoluteTime = 0
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var decoderSession: VTDecompressionSession?
    private var decoderFormat: CMVideoFormatDescription?
    private var encoderSession: VTCompressionSession?
    private var scalerPool: CVPixelBufferPool?
    private var scalerPoolW = 0
    private var scalerPoolH = 0
    private var waitingFramePixelBuffer: CVPixelBuffer?
    private var framePumpTimer: DispatchSourceTimer?
    private var lastEncoderRebuildAt: CFAbsoluteTime = 0
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private lazy var softCompositor = CIContext(options: [
        .useSoftwareRenderer: true,
        .cacheIntermediates: false,
        .workingColorSpace: srgbColorSpace,
        .outputColorSpace: srgbColorSpace,
    ])

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _running
    }

    var isVehicleConnected: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _vehicleConnected
    }

    func start(
        width: Int,
        height: Int,
        targetIPOverride: String?,
        onLog: @escaping (String) -> Void,
        onConnectionState: @escaping (Bool, String) -> Void,
        onKeyframeRequested: @escaping () -> Void,
        onControl: @escaping (CarPlayControl) -> Void
    ) {
        // 启动 CarPlay 仪表投屏前释放离屏导航推流端口
        if OffscreenNavigationCastEngine.shared.isRunning {
            _ = OffscreenNavigationCastEngine.shared.stop()
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()
            let quality = ProjectionSettingsStore.currentQualitySnapshot()
            self.configuredBitrateBps = max(800_000, min(6_000_000, quality.bitrateBps))
            self.configuredFpsCap = max(15, min(60, quality.fpsCap))
            self.configuredRoute = quality.route
            self.currentBufferDepth = max(6, min(24, quality.bufferDepth))
            self.adaptiveBufferEnabled = quality.adaptive
            self.handlebarMode = quality.handlebarMode
            self.fallbackToPassthrough = false
            self.sessionStartedAt = CFAbsoluteTimeGetCurrent()
            self.sessionHadJump = false
            self.lastAcceptedFrameAt = 0
            self.targetWidth = max(320, (width / 2) * 2)
            self.targetHeight = max(240, (height / 2) * 2)
            self.targetIPOverride = targetIPOverride
            self.onLog = onLog
            self.onConnectionState = onConnectionState
            self.onKeyframeRequested = onKeyframeRequested
            self.keyTranslator = ZeehoHandlebarKeyTranslator(
                keyMap: ZeehoHandlebarKeyMap.load(),
                onControl: { [weak self] control in
                    guard let self else { return }
                    if self.handlebarMode == "music" {
                        switch control {
                        case .knobPrevious, .previous: onControl(.previous)
                        case .knobNext, .next: onControl(.next)
                        case .select, .playPause: onControl(.playPause)
                        case .hookSwitch: onControl(.hookSwitch)
                        default: break
                        }
                    } else {
                        onControl(control)
                    }
                },
                onLog: onLog
            )
            self.installLifecycleObservers()
            self.ensureSessionKeyPair()
            self.startListenersLocked()
            self.startAnnouncementProbeLocked()
            self.stateLock.lock()
            self._running = true
            self.stateLock.unlock()
            let targets = ZeehoCastNetHelper.candidateGatewayIPs(override: targetIPOverride)
            let targetDesc = targets.first ?? CastWire.fallbackGoIP
            let routeLabel = self.configuredRoute == "passthrough" ? "直通" : (self.configuredRoute == "reencode" ? "重编码" : "自动")
            onLog("极核 CarPlay 仪表桥接已就绪（路线:\(routeLabel) · \(String(format: "%.2f", Double(self.configuredBitrateBps) / 1_000_000.0))Mbps/\(self.configuredFpsCap)fps · 缓冲\(self.currentBufferDepth)帧），探测 \(targetDesc):10930…")
            onConnectionState(false, "正在探测极核仪表 \(targetDesc):10930（请在车机切到投屏界面）")
        }
    }

    private func installLifecycleObservers() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.removeLifecycleObserversOnMain()
            let inBg = UIApplication.shared.applicationState == .background
            self.queue.async { [weak self] in self?.isAppInBackground = inBg }
            let nc = NotificationCenter.default
            self.lifecycleObservers = [
                nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    self?.queue.async {
                        guard let self else { return }
                        self.isAppInBackground = true
                        if self.configuredRoute == "auto" {
                            self.onLog?("进入后台/锁屏：CarPlay 自动切换直通路线保持不断流")
                            self.waitingForIDR = true
                            self.onKeyframeRequested?()
                        }
                    }
                },
                nc.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
                    self?.queue.async {
                        guard let self else { return }
                        self.isAppInBackground = true
                        if self.configuredRoute == "auto" {
                            self.waitingForIDR = true
                            self.onKeyframeRequested?()
                        }
                    }
                },
                nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    self?.queue.async {
                        guard let self else { return }
                        self.isAppInBackground = false
                        self.fallbackToPassthrough = false
                        if self.configuredRoute == "auto" {
                            self.waitingForIDR = true
                            self.forceNextKeyFrame = true
                            self.onKeyframeRequested?()
                        }
                    }
                },
            ]
        }
    }

    private func removeLifecycleObserversOnMain() {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        lifecycleObservers.removeAll()
    }

    func updateHandlebarMode(_ mode: String) {
        queue.async { [weak self] in
            self?.handlebarMode = mode
        }
    }

    func updateRoute(_ route: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.configuredRoute = route
            self.fallbackToPassthrough = false
            self.waitingForIDR = true
            self.forceNextKeyFrame = true
            self.onKeyframeRequested?()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    func updateKeyMap(_ keyMap: ZeehoHandlebarKeyMap) {
        queue.async { [weak self] in
            self?.keyTranslator?.updateKeyMap(keyMap)
        }
    }

    /// 接收 CarPlay 原生硬件编码的 H.264 Annex-B 访问单元：
    /// 支持三条路线：
    /// - 自动（推荐）：前台按设定画质（默认 1.75 Mbps）重编码；锁屏、切后台或系统回收编码器时瞬间无缝切直通；
    /// - 直通：直接转发 iPhone 原生 Annex-B 码流（每枚 IDR 自动补全 SPS+PPS），锁屏稳、零 CPU 开销；
    /// - 重编码：始终经 VideoToolbox 解码再按设定画质 Baseline 无 B 帧重编码。
    func enqueueH264(accessUnit: Data, isKeyFrame: Bool) {
        guard !accessUnit.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let active = self._running
            self.stateLock.unlock()
            guard active else { return }

            let units = (try? AnnexB.units(in: accessUnit)) ?? []
            var paramChanged = false
            var pictureUnits: [Data] = []
            var hasIDR = false
            for unit in units {
                guard let first = unit.first else { continue }
                let nalType = first & 0x1F
                if nalType == 7 {
                    if self.cachedSps != unit { self.cachedSps = unit; paramChanged = true }
                } else if nalType == 8 {
                    if self.cachedPps != unit { self.cachedPps = unit; paramChanged = true }
                } else if nalType == 5 {
                    hasIDR = true
                    pictureUnits.append(unit)
                } else if nalType == 1 {
                    pictureUnits.append(unit)
                }
            }
            guard !pictureUnits.isEmpty else { return }

            let effectiveIsKey = isKeyFrame || hasIDR
            let usePassthrough: Bool = {
                switch self.configuredRoute {
                case "passthrough":
                    return true
                case "reencode":
                    return false
                default: // "auto"
                    return self.isAppInBackground || self.fallbackToPassthrough
                }
            }()

            if usePassthrough {
                self.enqueuePassthroughLocked(pictureUnits: pictureUnits, isKey: effectiveIsKey)
                return
            }

            // 按设定帧率上限节流（仅作用于重编码路径，避免超载车机）
            let now = CFAbsoluteTimeGetCurrent()
            let minInterval = 1.0 / Double(max(15, self.configuredFpsCap))
            if !effectiveIsKey && !self.waitingForIDR && (now - self.lastAcceptedFrameAt) < (minInterval * 0.88) {
                return
            }
            self.lastAcceptedFrameAt = now

            if paramChanged || self.decoderSession == nil {
                guard let sps = self.cachedSps, let pps = self.cachedPps else {
                    if !self.hasReceivedCarPlayVideo { self.onKeyframeRequested?() }
                    return
                }
                if !self.recreateDecoderLocked(sps: sps, pps: pps) {
                    if self.configuredRoute == "auto" {
                        self.fallbackToPassthrough = true
                        self.onLog?("系统解码器不可用，自动切入直通路线")
                        self.enqueuePassthroughLocked(pictureUnits: pictureUnits, isKey: effectiveIsKey)
                    }
                    return
                }
            }

            guard let decoder = self.decoderSession, let format = self.decoderFormat else { return }
            guard let avcc = try? AnnexB.lengthPrefixed(pictureUnits), !avcc.isEmpty else { return }

            var block: CMBlockBuffer?
            var status = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: avcc.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: avcc.count,
                flags: 0,
                blockBufferOut: &block
            )
            guard status == noErr, let block else { return }
            status = avcc.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return OSStatus(-1) }
                return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
            }
            guard status == noErr else { return }

            var sample: CMSampleBuffer?
            var size = avcc.count
            var timing = CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: CMTime(seconds: CFAbsoluteTimeGetCurrent(), preferredTimescale: 90_000),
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

            var infoFlags = VTDecodeInfoFlags()
            let decStatus = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], frameRefcon: nil, infoFlagsOut: &infoFlags)
            if decStatus != noErr {
                self.invalidateDecoderLocked()
                if self.configuredRoute == "auto" {
                    self.fallbackToPassthrough = true
                    self.onLog?("系统解码中断 (\(decStatus))，自动切入直通路线")
                    self.enqueuePassthroughLocked(pictureUnits: pictureUnits, isKey: effectiveIsKey)
                }
                self.onKeyframeRequested?()
            }
        }
    }

    private func enqueuePassthroughLocked(pictureUnits: [Data], isKey: Bool) {
        var packet = Data(Self.audNAL)
        if isKey {
            guard let sps = cachedSps, let pps = cachedPps else {
                onKeyframeRequested?()
                return
            }
            packet.append(contentsOf: [0, 0, 0, 1])
            packet.append(sps)
            packet.append(contentsOf: [0, 0, 0, 1])
            packet.append(pps)
        }
        for unit in pictureUnits {
            packet.append(contentsOf: [0, 0, 0, 1])
            packet.append(unit)
        }
        guard !packet.isEmpty else { return }
        let isFirst = !hasReceivedCarPlayVideo
        hasReceivedCarPlayVideo = true
        if isFirst {
            onLog?("已收到 CarPlay 画面，正在直通推送至极核仪表")
            onConnectionState?(true, "极核仪表正在显示 CarPlay（直通）")
        }
        pushEncodedFrameToQueueLocked(packet, isKey: isKey)
    }

    private func pushEncodedFrameToQueueLocked(_ output: Data, isKey: Bool) {
        if isKey {
            waitingForIDR = false
            lastEncodedKeyframe = output
        } else if waitingForIDR {
            forceNextKeyFrame = true
            return
        }
        if frameQueue.count >= currentBufferDepth {
            frameQueue.removeAll(keepingCapacity: true)
            sessionHadJump = true
            if adaptiveBufferEnabled && currentBufferDepth < 24 {
                currentBufferDepth = min(24, currentBufferDepth + 2)
                let newDepth = currentBufferDepth
                onLog?("检测到画面缓冲跳帧，已自适应加深至 \(newDepth) 帧")
                Task { @MainActor in
                    _ = ProjectionSettingsStore.shared.recordAdaptiveJump()
                }
            }
            if isKey {
                frameQueue.append((data: output, isKey: true))
            } else {
                waitingForIDR = true
                forceNextKeyFrame = true
                onKeyframeRequested?()
                return
            }
        } else {
            frameQueue.append((data: output, isKey: isKey))
        }
        flushPendingDataPullLocked()
    }

    private func recreateDecoderLocked(sps: Data, pps: Data) -> Bool {
        invalidateDecoderLocked()
        let spsNS = sps as NSData
        let ppsNS = pps as NSData
        let pointers: [UnsafePointer<UInt8>] = [
            spsNS.bytes.assumingMemoryBound(to: UInt8.self),
            ppsNS.bytes.assumingMemoryBound(to: UInt8.self),
        ]
        let sizes: [Int] = [spsNS.length, ppsNS.length]
        var fmt: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: 2,
            parameterSetPointers: pointers,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: 4,
            formatDescriptionOut: &fmt
        )
        guard fmtStatus == noErr, let fmt else { return false }

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var cb = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: carPlayBridgeDecodeOutput,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fmt,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &cb,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else { return false }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        decoderFormat = fmt
        decoderSession = session
        return true
    }

    private func invalidateDecoderLocked() {
        if let dec = decoderSession {
            VTDecompressionSessionInvalidate(dec)
            decoderSession = nil
        }
        decoderFormat = nil
    }

    private func createEncoderLocked(width: Int, height: Int) {
        if let enc = encoderSession {
            VTCompressionSessionInvalidate(enc)
            encoderSession = nil
        }
        outputWidth = max(320, (width / 2) * 2)
        outputHeight = max(240, (height / 2) * 2)
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(outputWidth),
            height: Int32(outputHeight),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: carPlayBridgeEncodeOutput,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            onLog?("极核 CarPlay H.264 编码器初始化失败 (\(status))")
            return
        }
        let bytesPerSecLimit = max(120_000, configuredBitrateBps / 8)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: configuredFpsCap))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: configuredBitrateBps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: bytesPerSecLimit), NSNumber(value: 1)] as CFArray)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: configuredFpsCap))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            return
        }
        encoderSession = session
    }

    private func scaledBufferLocked(from source: CVPixelBuffer) -> CVPixelBuffer? {
        let srcW = CVPixelBufferGetWidth(source)
        let srcH = CVPixelBufferGetHeight(source)
        if srcW == outputWidth && srcH == outputHeight && CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA {
            CVBufferSetAttachment(source, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(source, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(source, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            return source
        }
        if scalerPool == nil || scalerPoolW != outputWidth || scalerPoolH != outputHeight {
            scalerPool = nil
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: outputWidth,
                kCVPixelBufferHeightKey: outputHeight,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
            ]
            var pool: CVPixelBufferPool?
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess {
                scalerPool = pool
                scalerPoolW = outputWidth
                scalerPoolH = outputHeight
            }
        }
        guard let pool = scalerPool else { return nil }
        var dest: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dest) == kCVReturnSuccess, let dest else { return nil }
        autoreleasepool {
            let ciSrc = CIImage(cvPixelBuffer: source)
            let bounds = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
            let scale = max(bounds.width / max(1, ciSrc.extent.width), bounds.height / max(1, ciSrc.extent.height))
            let scaled = ciSrc.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let tx = (bounds.width - scaled.extent.width) * 0.5 - scaled.extent.origin.x
            let ty = (bounds.height - scaled.extent.height) * 0.5 - scaled.extent.origin.y
            let placed = scaled.transformed(by: CGAffineTransform(translationX: tx, y: ty)).cropped(to: bounds)
            let blackBg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: bounds)
            softCompositor.render(placed.composited(over: blackBg), to: dest, bounds: bounds, colorSpace: srgbColorSpace)
        }
        CVBufferSetAttachment(dest, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(dest, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(dest, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return dest
    }

    /// 纯 CPU 绘制等待 CarPlay 首帧时的 1024×600 占位提示图，先点亮极核仪表并防拉帧超时断开
    private func waitingPlaceholderBufferLocked() -> CVPixelBuffer? {
        if let existing = waitingFramePixelBuffer,
           CVPixelBufferGetWidth(existing) == outputWidth,
           CVPixelBufferGetHeight(existing) == outputHeight {
            return existing
        }
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: outputWidth,
            kCVPixelBufferHeightKey: outputHeight,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, outputWidth, outputHeight, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            if let cg = CGContext(
                data: base,
                width: outputWidth,
                height: outputHeight,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmapInfo
            ) {
                let w = CGFloat(outputWidth)
                let h = CGFloat(outputHeight)
                cg.setFillColor(CGColor(srgbRed: 0.04, green: 0.06, blue: 0.10, alpha: 1))
                cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
                let cardW = min(w - 80, 720)
                let cardH: CGFloat = 180
                let cardRect = CGRect(x: (w - cardW) * 0.5, y: (h - cardH) * 0.5, width: cardW, height: cardH)
                let path = CGPath(roundedRect: cardRect, cornerWidth: 24, cornerHeight: 24, transform: nil)
                cg.addPath(path)
                cg.setFillColor(CGColor(srgbRed: 0.10, green: 0.14, blue: 0.22, alpha: 1))
                cg.fillPath()
                cg.addPath(path)
                cg.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.45))
                cg.setLineWidth(2)
                cg.strokePath()

                let titleFont = CTFontCreateUIFontForLanguage(.system, 34, nil) ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 34, nil)
                let subFont = CTFontCreateUIFontForLanguage(.system, 20, nil) ?? CTFontCreateWithName("HelveticaNeue" as CFString, 20, nil)
                cg.textMatrix = .identity
                let drawCentered: (String, CTFont, CGColor, CGFloat) -> Void = { text, font, color, y in
                    let attr = NSAttributedString(string: text, attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                    ])
                    let line = CTLineCreateWithAttributedString(attr as CFAttributedString)
                    let lineBounds = CTLineGetBoundsWithOptions(line, [])
                    cg.textPosition = CGPoint(x: (w - lineBounds.width) * 0.5, y: y)
                    CTLineDraw(line, cg)
                }
                drawCentered("极核仪表已连接 · 正在拉起 CarPlay", titleFont, CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), h * 0.5 + 16)
                drawCentered("车把物理按键映射已就绪，首帧画面到达后自动切换", subFont, CGColor(srgbRed: 0.68, green: 0.80, blue: 0.92, alpha: 1), h * 0.5 - 32)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        waitingFramePixelBuffer = buffer
        return buffer
    }

    private func encodePixelBufferLocked(_ pixelBuffer: CVPixelBuffer, forceKeyFrame: Bool, allowRetry: Bool = true) {
        if encoderSession == nil {
            createEncoderLocked(width: outputWidth, height: outputHeight)
        }
        guard let encoder = encoderSession else { return }
        guard let scaled = scaledBufferLocked(from: pixelBuffer) else { return }
        let needKey = forceKeyFrame || forceNextKeyFrame || waitingForIDR
        if needKey { forceNextKeyFrame = false }
        let pts = CMTime(seconds: CFAbsoluteTimeGetCurrent(), preferredTimescale: 90_000)
        let props: CFDictionary? = needKey ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary) : nil
        let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: scaled, presentationTimeStamp: pts, duration: .invalid, frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status != noErr {
            if configuredRoute == "auto" {
                fallbackToPassthrough = true
                onLog?("编码器被系统回收 (\(status))，已自动切换直通路线")
                waitingForIDR = true
                onKeyframeRequested?()
                return
            }
            let now = CFAbsoluteTimeGetCurrent()
            if allowRetry, now - lastEncoderRebuildAt >= 0.8 {
                lastEncoderRebuildAt = now
                createEncoderLocked(width: outputWidth, height: outputHeight)
                encodePixelBufferLocked(pixelBuffer, forceKeyFrame: true, allowRetry: false)
            } else if let frozen = lastEncodedKeyframe {
                frameQueue.append((data: frozen, isKey: true))
                flushPendingDataPullLocked()
            }
        }
    }

    fileprivate func handleDecodedCarPlayFrame(_ imageBuffer: CVPixelBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let active = self._running
            self.stateLock.unlock()
            guard active else { return }
            let isFirst = !self.hasReceivedCarPlayVideo
            self.hasReceivedCarPlayVideo = true
            if isFirst {
                self.onLog?("已收到 CarPlay 画面，正在转码推送至极核仪表 \(self.outputWidth)×\(self.outputHeight)")
                self.onConnectionState?(true, "极核仪表正在实时显示 CarPlay · 车把按键已生效")
            }
            self.encodePixelBufferLocked(imageBuffer, forceKeyFrame: isFirst || self.waitingForIDR)
        }
    }

    fileprivate func handleEncodedCarPlayFrame(_ sample: CMSampleBuffer) {
        queue.async { [weak self] in
            guard let self, CMSampleBufferDataIsReady(sample) else { return }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var total = 0
            var lengthAtOffset = 0
            var pointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &total, dataPointerOut: &pointer) == noErr, let pointer else { return }
            var rawAnnexB = Data()
            var hasAUD = false
            let bytes = UnsafeRawBufferPointer(start: pointer, count: total)
            var offset = 0
            while offset + 4 <= total {
                let b0 = UInt32(bytes[offset])
                let b1 = UInt32(bytes[offset + 1])
                let b2 = UInt32(bytes[offset + 2])
                let b3 = UInt32(bytes[offset + 3])
                let uLen = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
                offset += 4
                guard uLen > 0, uLen <= UInt32(total - offset) else { return }
                let length = Int(uLen)
                if (bytes[offset] & 0x1F) == 9 { hasAUD = true }
                rawAnnexB.append(contentsOf: [0, 0, 0, 1])
                rawAnnexB.append(contentsOf: bytes[offset..<(offset + length)])
                offset += length
            }
            guard !rawAnnexB.isEmpty else { return }
            var isKey = false
            var ps = Data()
            if let desc = CMSampleBufferGetFormatDescription(sample), CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_H264 {
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
                    isKey = true
                    for idx in 0..<2 {
                        var ptr: UnsafePointer<UInt8>?
                        var sz = 0
                        var cnt = 0
                        var hdr: Int32 = 0
                        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &sz, parameterSetCountOut: &cnt, nalUnitHeaderLengthOut: &hdr) == noErr, let ptr else { continue }
                        ps.append(contentsOf: [0, 0, 0, 1])
                        ps.append(UnsafeBufferPointer(start: ptr, count: sz))
                    }
                }
            }
            var output = Data()
            if !hasAUD { output.append(Self.audNAL) }
            if isKey { output.append(ps) }
            output.append(rawAnnexB)
            self.pushEncodedFrameToQueueLocked(output, isKey: isKey)
        }
    }

    private func startFramePumpLocked() {
        framePumpTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(450), repeating: .milliseconds(900))
        timer.setEventHandler { [weak self] in
            guard let self, self.mediaStarted else { return }
            if !self.hasReceivedCarPlayVideo, let placeholder = self.waitingPlaceholderBufferLocked() {
                self.encodePixelBufferLocked(placeholder, forceKeyFrame: true)
            }
        }
        timer.resume()
        framePumpTimer = timer
    }

    private func startListenersLocked() {
        let endpoints = [
            (CastWire.portControl, "control"),
            (CastWire.portIosMedia, "media-ios"),
            (CastWire.portIosData, "data-ios"),
            (CastWire.portMedia, "media"),
            (CastWire.portData, "data"),
        ]
        let params = ZeehoCastNetHelper.makeVehicleWifiTCPParameters()
        for (port, name) in endpoints {
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)),
                  let listener = try? NWListener(using: params, on: nwPort) else {
                onLog?("极核仪表端口 \(port) 监听失败")
                continue
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.acceptLocked(conn, channel: name)
            }
            listener.start(queue: queue)
            listeners.append(listener)
        }
    }

    private func startAnnouncementProbeLocked() {
        announcementTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(2500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let running = self._running
            self.stateLock.unlock()
            guard running, self.connections.isEmpty else { return }
            self.sendAnnouncementProbeOnceLocked()
        }
        timer.resume()
        announcementTimer = timer
    }

    private func sendAnnouncementProbeOnceLocked() {
        let targets = ZeehoCastNetHelper.candidateGatewayIPs(override: targetIPOverride)
        let body = (try? JSONSerialization.data(withJSONObject: ["phoneType": "iOS", "packageName": "io.github.Tam.zeehocoui"])) ?? Data()
        guard let packet = try? CastWire.ControlFrame(type: CastWire.statusProbeRequest, code: 0, body: body).encoded(),
              let port = NWEndpoint.Port(rawValue: UInt16(CastWire.portStatus)) else { return }
        let probeParams = ZeehoCastNetHelper.makeVehicleWifiTCPParameters()
        for host in targets {
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: probeParams)
            conn.stateUpdateHandler = { [weak self, weak conn] state in
                switch state {
                case .ready:
                    conn?.send(content: packet, completion: .contentProcessed { _ in
                        conn?.receive(minimumIncompleteLength: 16, maximumLength: 256) { data, _, _, _ in
                            if let data, !data.isEmpty {
                                self?.onLog?("极核仪表 \(host):10930 已应答，正在建立投屏通道")
                            }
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

    private func acceptLocked(_ connection: NWConnection, channel: String) {
        if channel == "media" || channel == "media-ios" {
            if let old = mediaConnection, old !== connection { detachConnectionLocked(old, channel: channel) }
            mediaConnection = connection
        } else if channel == "data" || channel == "data-ios" {
            if let old = pendingDataConnection, old !== connection { detachConnectionLocked(old, channel: channel) }
            pendingDataConnection = connection
            pendingDataPulls = 0
            sentFirstFrame = false
        }
        connections.append(connection)
        if channel == "control" { controlConnection = connection }
        stateLock.lock(); _vehicleConnected = true; stateLock.unlock()
        onLog?("极核仪表已回连 \(channel) 通道")
        onConnectionState?(true, "极核仪表已连接 · 车把按键映射已启用")
        connection.start(queue: queue)
        receiveLocked(connection, channel: channel, buffer: Data())
    }

    private func detachConnectionLocked(_ connection: NWConnection, channel: String) {
        let key = ObjectIdentifier(connection)
        keepaliveTimers.removeValue(forKey: key)?.cancel()
        connection.cancel()
        connections.removeAll { $0 === connection }
        if controlConnection === connection {
            controlConnection = nil
            reverseStarted = false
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
            stateLock.lock(); _vehicleConnected = false; stateLock.unlock()
            mediaStarted = false
            configured = false
            sentFirstFrame = false
            onLog?("极核仪表已断开，等待自动重连")
            onConnectionState?(false, "等待极核仪表重连（10930 探测中）")
        }
    }

    private func receiveLocked(_ connection: NWConnection, channel: String, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = buffer
            if let chunk, !chunk.isEmpty { bytes.append(chunk) }
            if error != nil {
                self.detachConnectionLocked(connection, channel: channel)
                return
            }
            do {
                while !bytes.isEmpty {
                    let consumed = try self.consumeLocked(bytes, connection: connection, channel: channel)
                    guard consumed > 0 else { break }
                    bytes = Data(bytes.dropFirst(consumed))
                }
                if complete {
                    self.detachConnectionLocked(connection, channel: channel)
                    return
                }
                self.receiveLocked(connection, channel: channel, buffer: bytes)
            } catch {
                self.onLog?("极核协议帧异常 (\(channel)): \(error.localizedDescription)")
                self.detachConnectionLocked(connection, channel: channel)
            }
        }
    }

    private func consumeLocked(_ bytes: Data, connection: NWConnection, channel: String) throws -> Int {
        if channel == "control" {
            guard bytes.count >= CastWire.controlHeader else { return 0 }
            let count = Int(bytes.navReadI32LE(at: 4))
            guard count >= CastWire.controlMin, count <= CastWire.controlMax else { throw CastWire.CodecError.invalidControlLength(count) }
            guard bytes.count >= count else { return 0 }
            guard let request = try CastWire.decodeControlFrame(bytes) else { return count }
            switch request.type {
            case CastWire.msgPing, CastWire.msgAck, CastWire.msgInfoA, CastWire.msgInfoB, CastWire.msgQuerySpeed, CastWire.msgRunningLog, 0x00010740, 0x00010040:
                try sendLocked(CastWire.ControlFrame(type: request.type + 1, code: request.code), on: connection)
                if request.type == CastWire.msgInfoB {
                    if !reverseStarted {
                        reverseStarted = true
                        let stateBody = (try? JSONSerialization.data(withJSONObject: ["state": 0, "msg": ""])) ?? Data()
                        try sendLocked(CastWire.ControlFrame(type: CastWire.msgSessionState, code: 1, body: stateBody), on: connection)
                        let dispRot: [String: Any] = ["displayRotation": 0, "width": min(targetWidth, targetHeight), "height": max(targetWidth, targetHeight), "enableAccessibility": false, "enableAOAHid": false, "mode": 2]
                        if let d = try? JSONSerialization.data(withJSONObject: dispRot) {
                            try sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayConfigRotated, code: 2, body: d), on: connection)
                        }
                        let dispMain: [String: Any] = ["displayRotation": 1, "width": targetWidth, "height": targetHeight, "enableAccessibility": false, "enableAOAHid": false, "mode": 1]
                        if let d = try? JSONSerialization.data(withJSONObject: dispMain) {
                            try sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayConfig, code: 3, body: d), on: connection)
                        }
                        try sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayReset, code: 4), on: connection)
                        if let d = try? JSONSerialization.data(withJSONObject: ["isMaskVisible": false]) {
                            try sendLocked(CastWire.ControlFrame(type: CastWire.msgDisplayMask, code: 5, body: d), on: connection)
                        }
                    }
                    try sendLocked(CastWire.ControlFrame(type: CastWire.msgMirrorControl, code: 6, body: Data("{\"control\":1}".utf8)), on: connection)
                    startKeepaliveLocked(on: connection)
                }
            case CastWire.msgClientInfoRequest:
                if let reply = phoneInfoReplyLocked(for: request.body) {
                    try sendLocked(CastWire.ControlFrame(type: CastWire.msgClientInfo, code: request.code, body: reply), on: connection)
                    onLog?("极核仪表身份握手完成")
                }
            case CastWire.msgButtonEvent:
                try sendLocked(CastWire.ControlFrame(type: request.type + 1, code: request.code), on: connection)
                if let (code, type) = Self.parsePxcButtonPayload(request.body) {
                    keyTranslator?.handle(.pxcButton(code: code, type: type))
                }
            case CastWire.msgSwitchFront:
                try sendLocked(CastWire.ControlFrame(type: request.type + 1, code: request.code), on: connection)
                keyTranslator?.handle(.switchFront)
            case 0x00010450:
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let offsetMs = Int64(TimeZone.current.secondsFromGMT()) * 1000
                let payload: [String: Any] = ["time": nowMs, "currentTime": nowMs + offsetMs, "currentTimeZone": TimeZone.current.identifier]
                if let data = try? JSONSerialization.data(withJSONObject: payload) {
                    try sendLocked(CastWire.ControlFrame(type: request.type + 1, code: request.code, body: data), on: connection)
                }
            case CastWire.msgSerialCheck:
                try sendLocked(CastWire.ControlFrame(type: CastWire.msgSerialAck, code: request.code), on: connection)
            default: break
            }
            return count
        }
        guard bytes.count >= CastWire.mediaHeader else { return 0 }
        let bodyLength = Int(bytes.navReadU16LE(at: 2))
        let count = CastWire.mediaHeader + bodyLength
        guard bytes.count >= count else { return 0 }
        guard let request = try CastWire.decodeMediaFrame(bytes) else { return count }
        if channel == "media" || channel == "media-ios" {
            try handleMediaLocked(request, connection: connection, iosMode: channel == "media-ios")
            return count
        }
        if request.command == CastWire.cmdPullFrame {
            if channel == "data-ios" { isIosMediaMode = true }
            pendingDataConnection = connection
            pendingDataPulls += 1
            flushPendingDataPullLocked()
        }
        return count
    }

    private func handleMediaLocked(_ request: CastWire.MediaFrame, connection: NWConnection, iosMode: Bool) throws {
        switch request.command {
        case CastWire.cmdConfigure:
            let parsed = try CastWire.CaptureConfig.parse(request.body)
            isIosMediaMode = iosMode
            useExtendedFrame = iosMode ? false : (request.body.count == CastWire.captureConfigMinBytes && parsed.extended)
            configured = true
            mediaStarted = false
            sentFirstFrame = false
            frameIndex = 0
            let replyW = (iosMode && parsed.width == 1024) ? 1024 : targetWidth
            let replyH = (iosMode && parsed.width == 1024 && (parsed.height == 480 || parsed.height == 488 || parsed.height == 600)) ? 600 : targetHeight
            createEncoderLocked(width: replyW, height: replyH)
            let fullReply = CastWire.CaptureConfig.encoderReply(codec: Int32(CastWire.codecAVC), width: replyW, height: replyH, extendedAck: useExtendedFrame)
            let response = useExtendedFrame ? fullReply : fullReply.prefix(8)
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdConfigureAck, serial: request.serial, body: Data(response)).encoded(), on: connection)
            onLog?("极核仪表已协商 CarPlay 视频流 \(replyW)×\(replyH) (Baseline H.264)")
            if !hasReceivedCarPlayVideo, let placeholder = waitingPlaceholderBufferLocked() {
                encodePixelBufferLocked(placeholder, forceKeyFrame: true)
            }
        case CastWire.cmdHeartbeatA:
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdHeartbeatAReply, serial: request.serial, body: CastWire.heartbeatReply).encoded(), on: connection)
        case CastWire.cmdHeartbeatB:
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdHeartbeatBReply, serial: request.serial).encoded(), on: connection)
        case CastWire.cmdViewConfig:
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdViewConfigReply, serial: request.serial, body: Data(CastWire.viewConfigReplyJSON.utf8)).encoded(), on: connection)
        case CastWire.cmdStart:
            guard configured else { return }
            mediaStarted = true
            waitingForIDR = true
            forceNextKeyFrame = true
            frameQueue.removeAll(keepingCapacity: true)
            sentFirstFrame = false
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdStartAck, serial: request.serial).encoded(), on: connection)
            onLog?("极核仪表开始拉取 CarPlay 画面，先送首帧保活并请求 CarPlay 关键帧")
            onConnectionState?(true, hasReceivedCarPlayVideo ? "极核仪表正在显示 CarPlay · 车把按键已生效" : "极核仪表已点亮 · 等待 CarPlay 首帧")
            startFramePumpLocked()
            if !hasReceivedCarPlayVideo, let placeholder = waitingPlaceholderBufferLocked() {
                encodePixelBufferLocked(placeholder, forceKeyFrame: true)
            }
            onKeyframeRequested?()
            flushPendingDataPullLocked()
        case CastWire.cmdScreenEvent:
            // 真机 BACK (0x0414) / HOME (0x0412) 系统键经 0x20 媒体辅控帧上报
            if request.body.count >= 10 {
                let eventType = Int16(bitPattern: request.body.navReadU16LE(at: 0))
                let keyValue = Int16(bitPattern: request.body.navReadU16LE(at: 8))
                if eventType == 4 {
                    keyTranslator?.handle(.systemKey(keyValue: keyValue))
                }
            }
        default:
            try sendLocked(CastWire.MediaFrame(command: 0x7F02, serial: request.serial).encoded(), on: connection)
        }
    }

    private func scheduleCarPlayPullIdleKeepaliveLocked() {
        guard mediaStarted, pendingDataPulls > 0, frameQueue.isEmpty, pendingDataConnection != nil else {
            pullIdleTimer?.cancel()
            pullIdleTimer = nil
            return
        }
        guard pullIdleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pullIdleTimer?.cancel()
            self.pullIdleTimer = nil
            guard self.mediaStarted, self.pendingDataPulls > 0, self.frameQueue.isEmpty, let conn = self.pendingDataConnection else { return }
            self.pendingDataPulls -= 1
            conn.send(content: Data([0, 0, 0, 0]), completion: .contentProcessed { _ in })
            if self.pendingDataPulls > 0 {
                self.scheduleCarPlayPullIdleKeepaliveLocked()
            }
        }
        timer.resume()
        pullIdleTimer = timer
    }

    private func flushPendingDataPullLocked() {
        guard mediaStarted, let connection = pendingDataConnection else { return }
        while pendingDataPulls > 0 && !frameQueue.isEmpty {
            let item = frameQueue.removeFirst()
            if !sentFirstFrame && !item.isKey {
                waitingForIDR = true
                forceNextKeyFrame = true
                onKeyframeRequested?()
                continue
            }
            pullIdleTimer?.cancel()
            pullIdleTimer = nil
            pendingDataPulls -= 1
            var payload = CastWire.encodeFramePacket(item.data, index: frameIndex, extended: useExtendedFrame)
            if useExtendedFrame { frameIndex &+= 1 }
            if !sentFirstFrame {
                if !useExtendedFrame {
                    payload = Data(repeating: 0, count: 8) + payload
                }
                sentFirstFrame = true
                let byteCount = payload.count
                connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                    self?.onLog?(error == nil ? "CarPlay 首帧已投送至极核仪表 (\(byteCount) B)" : "CarPlay 首帧发送失败")
                })
            } else {
                connection.send(content: payload, completion: .contentProcessed { _ in })
            }
        }
        if pendingDataPulls > 0 && frameQueue.isEmpty {
            scheduleCarPlayPullIdleKeepaliveLocked()
        }
    }

    private func startKeepaliveLocked(on connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        keepaliveTimers.removeValue(forKey: key)?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection, self.controlConnection === connection else { return }
            let seq = self.nextKeepaliveCode
            self.nextKeepaliveCode &+= 1
            try? self.sendLocked(CastWire.ControlFrame(type: CastWire.msgPing, code: seq), on: connection)
        }
        timer.resume()
        keepaliveTimers[key] = timer
    }

    private func sendLocked(_ frame: CastWire.ControlFrame, on connection: NWConnection) throws { try sendLocked(frame.encoded(), on: connection) }
    private func sendLocked(_ data: Data, on connection: NWConnection) throws { connection.send(content: data, completion: .contentProcessed { _ in }) }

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

    private func phoneInfoReplyLocked(for body: Data) -> Data? {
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
            "versionCode": Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 105,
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

    private static func parsePxcButtonPayload(_ body: Data) -> (code: Int, type: Int)? {
        var clean = body
        while clean.last == 0 { clean.removeLast() }
        guard let obj = try? JSONSerialization.jsonObject(with: clean) as? [String: Any] else { return nil }
        func intVal(_ raw: Any?) -> Int? {
            if let i = raw as? Int { return i }
            if let n = raw as? NSNumber { return n.intValue }
            if let s = raw as? String { return Int(s) }
            return nil
        }
        guard let code = intVal(obj["code"]), let type = intVal(obj["type"]) else { return nil }
        return (code, type)
    }

    private func stopLocked() {
        let shouldRecordAdaptive = hasReceivedCarPlayVideo && adaptiveBufferEnabled && (CFAbsoluteTimeGetCurrent() - sessionStartedAt) >= 20.0
        let hadJump = sessionHadJump
        if shouldRecordAdaptive {
            Task { @MainActor in
                ProjectionSettingsStore.shared.recordAdaptiveSessionComplete(hadJumps: hadJump)
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.removeLifecycleObserversOnMain()
        }
        pullIdleTimer?.cancel()
        pullIdleTimer = nil
        framePumpTimer?.cancel()
        framePumpTimer = nil
        announcementTimer?.cancel()
        announcementTimer = nil
        if let ctrl = controlConnection {
            try? sendLocked(CastWire.ControlFrame(type: CastWire.msgMirrorControl, code: Int32(bitPattern: UInt32.max), body: Data("{\"control\":0}".utf8)), on: ctrl)
        }
        controlConnection = nil
        mediaConnection = nil
        reverseStarted = false
        keepaliveTimers.values.forEach { $0.cancel() }
        keepaliveTimers.removeAll()
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        connections.forEach { $0.cancel() }
        connections.removeAll()
        invalidateDecoderLocked()
        if let enc = encoderSession {
            VTCompressionSessionInvalidate(enc)
            encoderSession = nil
        }
        scalerPool = nil
        scalerPoolW = 0
        scalerPoolH = 0
        waitingFramePixelBuffer = nil
        keyTranslator?.reset()
        pendingDataConnection = nil
        pendingDataPulls = 0
        frameQueue.removeAll(keepingCapacity: false)
        waitingForIDR = true
        forceNextKeyFrame = true
        lastEncodedKeyframe = nil
        cachedSps = nil
        cachedPps = nil
        sentFirstFrame = false
        hasReceivedCarPlayVideo = false
        mediaStarted = false
        configured = false
        frameIndex = 0
        stateLock.lock()
        _running = false
        _vehicleConnected = false
        stateLock.unlock()
    }
}

private let carPlayBridgeDecodeOutput: VTDecompressionOutputCallback = { refcon, _, status, _, imageBuffer, _, _ in
    guard status == noErr, let refcon, let imageBuffer else { return }
    let bridge = Unmanaged<ZeehoCarPlayInstrumentBridge>.fromOpaque(refcon).takeUnretainedValue()
    bridge.handleDecodedCarPlayFrame(imageBuffer)
}

private let carPlayBridgeEncodeOutput: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
    guard let refcon else { return }
    let bridge = Unmanaged<ZeehoCarPlayInstrumentBridge>.fromOpaque(refcon).takeUnretainedValue()
    guard status == noErr, let sampleBuffer else {
        if status != noErr {
            bridge.handleEncoderCallbackError(status)
        }
        return
    }
    bridge.handleEncodedCarPlayFrame(sampleBuffer)
}

extension ZeehoCarPlayInstrumentBridge {
    fileprivate func handleEncoderCallbackError(_ status: OSStatus) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.configuredRoute == "auto" {
                self.fallbackToPassthrough = true
                self.waitingForIDR = true
                self.onLog?("编码回调异常 (\(status))，已自动切直通路线")
                self.onKeyframeRequested?()
            }
        }
    }
}

/// 统一投屏、画质与 CarPlay 画面缓冲自适应配置中心（主 App 与镜像扩展共享 App Group 同步生效）
@MainActor
final class ProjectionSettingsStore: ObservableObject {
    static let shared = ProjectionSettingsStore()

    enum ProjectionMode: String, CaseIterable, Identifiable {
        case carPlay = "carPlay"
        case screenMirror = "screenMirror"
        var id: String { rawValue }
        var title: String { self == .carPlay ? "CarPlay" : "手机镜像" }
    }

    enum CarPlayVideoRoute: String, CaseIterable, Identifiable {
        case auto = "auto"
        case passthrough = "passthrough"
        case reencode = "reencode"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: return "自动"
            case .passthrough: return "直通"
            case .reencode: return "重编码"
            }
        }
        var summary: String {
            switch self {
            case .auto:
                return "前台按设定画质重编码；锁屏、切到别的 App 或编码器被系统回收时，自动改发 iPhone 原生直通画面。多数车用这一档。"
            case .passthrough:
                return "始终直接转发 iPhone 原生 CarPlay H.264 画面，零重编码开销、锁屏不断流；此时画质码率滑块对它无效。"
            case .reencode:
                return "始终按当前画质（码率与帧率上限）重新编码为车机兼容 Baseline H.264 流，适合对码流挑剔的仪表固件。"
            }
        }
    }

    enum BitrateTier: Int, CaseIterable, Identifiable {
        case smooth = 0
        case standard = 1
        case clear = 2
        case ultra = 3
        case extreme = 4

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .smooth: return "流畅"
            case .standard: return "标准"
            case .clear: return "清晰"
            case .ultra: return "超清"
            case .extreme: return "极致"
            }
        }
        var bps: Int {
            switch self {
            case .smooth: return 1_000_000
            case .standard: return 1_750_000
            case .clear: return 2_500_000
            case .ultra: return 3_500_000
            case .extreme: return 5_000_000
            }
        }
        var mbpsText: String {
            switch self {
            case .smooth: return "1.00"
            case .standard: return "1.75"
            case .clear: return "2.50"
            case .ultra: return "3.50"
            case .extreme: return "5.00"
            }
        }
        var note: String {
            switch self {
            case .smooth: return "低带宽省电档，热点拥挤或远距稳定优先"
            case .standard: return "车机实测稳态码率，车机确定吃得下"
            case .clear: return "文字更锐利，多数热点环境流畅运行"
            case .ultra: return "高清晰度细节，若卡顿或拖影请退回一档"
            case .extreme: return "最高码率测试档，仅建议极佳信号下尝试"
            }
        }
    }

    enum CarPlayDisplayDensity: String, CaseIterable, Identifiable {
        case compact = "compact"
        case standard = "standard"
        case spacious = "spacious"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .compact: return "紧凑"
            case .standard: return "标准"
            case .spacious: return "宽阔"
            }
        }

        /// 均严格保持极核仪表 1024:600 (1.71:1) 黄金纵横比，无拉伸零黑边
        var pixelWidth: Int {
            switch self {
            case .compact: return 1024
            case .standard: return 1216
            case .spacious: return 1408
            }
        }

        var pixelHeight: Int {
            switch self {
            case .compact: return 600
            case .standard: return 712
            case .spacious: return 824
            }
        }

        var widthPhysicalMM: Int {
            switch self {
            case .compact: return 175
            case .standard: return 230
            case .spacious: return 275
            }
        }

        var summary: String {
            switch self {
            case .compact:
                return "1024×600 大图标模式，字号与点击目标最大，适合戴厚手套远距离盲操。"
            case .standard:
                return "1216×712 舒展布局（推荐）：保持 1.71:1 零黑边比例的同时把可用视野扩大 41%，图标间距舒适、地图更开阔。"
            case .spacious:
                return "1408×824 高信息密度，同屏显示更多导航卡片与列表条目，视野最宽阔。"
            }
        }
    }

    enum CarPlayHandlebarMode: String, CaseIterable, Identifiable {
        case music = "music"
        case carPlay = "carPlay"
        var id: String { rawValue }
        var title: String { self == .music ? "控制音乐" : "控制 CarPlay" }
        var summary: String {
            self == .music
                ? "车把方向键与 OK 键仅控制切歌和播放/暂停，不干扰 CarPlay 界面焦点。"
                : "车把 OK / BACK / 四向方向键直接控制 CarPlay 光标、确认、返回、主页与 Siri。"
        }
    }

    static let supportedFpsCaps: [Int] = [20, 25, 30, 40, 50, 60]

    private static let modeKey = "zeehocoui.proj.mode.v1"
    private static let routeKey = "zeehocoui.proj.route.v1"
    private static let bitrateTierKey = "zeehocoui.proj.bitrate_tier.v1"
    private static let fpsCapKey = "zeehocoui.proj.fps_cap.v1"
    private static let adaptiveKey = "zeehocoui.proj.adaptive_buf.v1"
    private static let depthKey = "zeehocoui.proj.adapted_depth.v1"
    private static let sessionsKey = "zeehocoui.proj.learned_sessions.v1"
    private static let autoStartKey = "zeehocoui.proj.autostart.v1"
    private static let handlebarModeKey = "zeehocoui.proj.handlebar_mode.v1"
    private static let carPlayDensityKey = "zeehocoui.proj.carplay_density.v1"
    private static let localPreviewKey = "zeehocoui.proj.local_preview.v1"
    private static let navLandscapeKey = "zeehocoui.proj.nav_landscape.v1"
    private static let sharedQualityKey = "zeehocoui.projection.quality.v1"

    @Published var mode: ProjectionMode { didSet { save() } }
    @Published var carPlayRoute: CarPlayVideoRoute {
        didSet {
            save()
            ZeehoCarPlayInstrumentBridge.shared.updateRoute(carPlayRoute.rawValue)
        }
    }
    @Published var bitrateTier: BitrateTier { didSet { save() } }
    @Published var fpsCap: Int { didSet { save() } }
    @Published var adaptiveBufferEnabled: Bool { didSet { save() } }
    @Published var adaptedBufferDepth: Int { didSet { save() } }
    @Published var learnedSessions: Int { didSet { save() } }
    @Published var autoStartOnVehicleWifi: Bool { didSet { save() } }
    @Published var handlebarMode: CarPlayHandlebarMode {
        didSet {
            save()
            ZeehoCarPlayInstrumentBridge.shared.updateHandlebarMode(handlebarMode.rawValue)
        }
    }
    @Published var carPlayDensity: CarPlayDisplayDensity { didSet { save() } }
    @Published var localPreviewOnly: Bool { didSet { save() } }
    @Published var navDefaultLandscape: Bool { didSet { save() } }

    private init() {
        let d = UserDefaults.standard
        mode = ProjectionMode(rawValue: d.string(forKey: Self.modeKey) ?? "") ?? .carPlay
        carPlayRoute = CarPlayVideoRoute(rawValue: d.string(forKey: Self.routeKey) ?? "") ?? .auto
        if d.object(forKey: Self.bitrateTierKey) != nil,
           let tier = BitrateTier(rawValue: d.integer(forKey: Self.bitrateTierKey)) {
            bitrateTier = tier
        } else {
            bitrateTier = .standard
        }
        let savedFps = d.integer(forKey: Self.fpsCapKey)
        fpsCap = Self.supportedFpsCaps.contains(savedFps) ? savedFps : 30
        adaptiveBufferEnabled = d.object(forKey: Self.adaptiveKey) == nil ? true : d.bool(forKey: Self.adaptiveKey)
        let savedDepth = d.integer(forKey: Self.depthKey)
        adaptedBufferDepth = (6...24).contains(savedDepth) ? savedDepth : 12
        learnedSessions = max(0, d.integer(forKey: Self.sessionsKey))
        autoStartOnVehicleWifi = d.bool(forKey: Self.autoStartKey)
        handlebarMode = CarPlayHandlebarMode(rawValue: d.string(forKey: Self.handlebarModeKey) ?? "") ?? .carPlay
        carPlayDensity = CarPlayDisplayDensity(rawValue: d.string(forKey: Self.carPlayDensityKey) ?? "") ?? .standard
        localPreviewOnly = d.bool(forKey: Self.localPreviewKey)
        navDefaultLandscape = d.bool(forKey: Self.navLandscapeKey)
        syncToAppGroup()
    }

    var bitsPerPixelPerFrame: Double {
        let pixelsPerSec = 1024.0 * 600.0 * Double(max(15, fpsCap))
        return Double(bitrateTier.bps) / pixelsPerSec
    }

    var relativeToBaseline: Double {
        Double(bitrateTier.bps) / 1_750_000.0
    }

    var qualitySummaryText: String {
        "\(bitrateTier.title) · \(bitrateTier.mbpsText) Mbps"
    }

    @discardableResult
    func recordAdaptiveJump() -> Int {
        guard adaptiveBufferEnabled else { return adaptedBufferDepth }
        if adaptedBufferDepth < 24 {
            adaptedBufferDepth = min(24, adaptedBufferDepth + 2)
        }
        return adaptedBufferDepth
    }

    func recordAdaptiveSessionComplete(hadJumps: Bool) {
        guard adaptiveBufferEnabled else { return }
        learnedSessions += 1
        if !hadJumps && adaptedBufferDepth > 8 {
            adaptedBufferDepth -= 1
        }
    }

    func resetAdaptiveBuffer() {
        adaptedBufferDepth = 12
        learnedSessions = 0
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(mode.rawValue, forKey: Self.modeKey)
        d.set(carPlayRoute.rawValue, forKey: Self.routeKey)
        d.set(bitrateTier.rawValue, forKey: Self.bitrateTierKey)
        d.set(fpsCap, forKey: Self.fpsCapKey)
        d.set(adaptiveBufferEnabled, forKey: Self.adaptiveKey)
        d.set(adaptedBufferDepth, forKey: Self.depthKey)
        d.set(learnedSessions, forKey: Self.sessionsKey)
        d.set(autoStartOnVehicleWifi, forKey: Self.autoStartKey)
        d.set(handlebarMode.rawValue, forKey: Self.handlebarModeKey)
        d.set(carPlayDensity.rawValue, forKey: Self.carPlayDensityKey)
        d.set(localPreviewOnly, forKey: Self.localPreviewKey)
        d.set(navDefaultLandscape, forKey: Self.navLandscapeKey)
        syncToAppGroup()
    }

    private func syncToAppGroup() {
        let payload: [String: Any] = [
            "bitrateBps": bitrateTier.bps,
            "fpsCap": fpsCap,
            "bufferDepth": adaptedBufferDepth,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        if let groupDefaults = UserDefaults(suiteName: AppGroup.current()) {
            groupDefaults.set(text, forKey: Self.sharedQualityKey)
            groupDefaults.synchronize()
        }
    }

    nonisolated static func currentQualitySnapshot() -> (bitrateBps: Int, fpsCap: Int, route: String, bufferDepth: Int, adaptive: Bool, handlebarMode: String) {
        let d = UserDefaults.standard
        let tierRaw = d.object(forKey: bitrateTierKey) != nil ? d.integer(forKey: bitrateTierKey) : 1
        let bps: Int = {
            switch tierRaw {
            case 0: return 1_000_000
            case 1: return 1_750_000
            case 2: return 2_500_000
            case 3: return 3_500_000
            case 4: return 5_000_000
            default: return 1_750_000
            }
        }()
        let savedFps = d.integer(forKey: fpsCapKey)
        let fps = (15...60).contains(savedFps) ? savedFps : 30
        let route = d.string(forKey: routeKey) ?? "auto"
        let savedDepth = d.integer(forKey: depthKey)
        let depth = (6...24).contains(savedDepth) ? savedDepth : 12
        let adaptive = d.object(forKey: adaptiveKey) == nil ? true : d.bool(forKey: adaptiveKey)
        let hb = d.string(forKey: handlebarModeKey) ?? "carPlay"
        return (bps, fps, route, depth, adaptive, hb)
    }
}

enum ZeehoCastNetHelper {
    /// 极核车机专属 Wi-Fi TCP 参数：禁用 Nagle 延迟 + 强绑 Wi-Fi 网卡 + 禁止蜂窝网络并发撕裂连接
    static func makeVehicleWifiTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredInterfaceType = .wifi
        params.prohibitedInterfaceTypes = [.cellular]
        params.allowLocalEndpointReuse = true
        return params
    }

    /// 实时探测车机 10930 投屏端口连通状态（给统一投屏页「车机连接 · 重新检测」使用）
    static func probeDashboardPort10930(overrideIP: String?) async -> (reachable: Bool, host: String, detail: String) {
        let candidates = candidateGatewayIPs(override: overrideIP)
        let host = candidates.first ?? CastWire.fallbackGoIP
        guard let port = NWEndpoint.Port(rawValue: UInt16(CastWire.portStatus)) else {
            return (false, host, "端口参数无效")
        }
        return await withCheckedContinuation { cont in
            let lock = NSLock()
            var finished = false
            let finish: (Bool, String) -> Void = { ok, msg in
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                lock.unlock()
                cont.resume(returning: (ok, host, msg))
            }
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: makeVehicleWifiTCPParameters())
            let q = DispatchQueue(label: "io.github.Tam.zeehocoui.probe10930")
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.cancel()
                    finish(true, "\(host) · 车机 10930 端口在线就绪，点「开始投屏」即可出画面")
                case .failed(let err):
                    conn.cancel()
                    let msg = err.localizedDescription
                    if msg.localizedCaseInsensitiveContains("refused") {
                        finish(false, "\(host) · 车机在线，但 10930 未在监听。请在车机切到投屏页或重连车机热点后再点重新检测")
                    } else {
                        finish(false, "\(host) · 暂连不上车机。请先将手机 Wi-Fi 连到车机热点，再点重新检测")
                    }
                case .cancelled:
                    break
                default:
                    break
                }
            }
            conn.start(queue: q)
            q.asyncAfter(deadline: .now() + 2.2) {
                conn.cancel()
                finish(false, "\(host) · 连接超时。请先将手机 Wi-Fi 连到车机热点，再点重新检测")
            }
        }
    }
    /// 自动推导当前 Wi-Fi 网段网关 IP（如 192.168.0.1 / 192.168.43.1 / 192.168.49.1），用于向极核仪表 10930 端口主动发送投屏探针
    static func candidateGatewayIPs(override: String?) -> [String] {
        var ips: [String] = []
        if let override = override?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            ips.append(override)
        }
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
        if !ips.contains(CastWire.fallbackGoIP) {
            ips.append(CastWire.fallbackGoIP)
        }
        return ips
    }
}

private let offscreenNavCastOutput: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
    guard let refcon else { return }
    let engine = Unmanaged<OffscreenNavigationCastEngine>.fromOpaque(refcon).takeUnretainedValue()
    guard status == noErr, let sampleBuffer else {
        if status != noErr {
            engine.handleEncoderCallbackError(status)
        }
        return
    }
    engine.encodedFrame(sampleBuffer)
}

private extension Data {
    func navReadI32LE(at offset: Int) -> Int32 {
        let i = startIndex + offset
        return Int32(bitPattern: UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24)
    }
    func navReadU16LE(at offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }
}
