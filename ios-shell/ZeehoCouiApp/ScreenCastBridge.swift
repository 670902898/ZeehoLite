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
    private var cruise = false
    private var overview = false
    private var renderStyle = "auto" // "auto" = 亮屏原生地图+锁屏自动切超清 2D 矢量街图; "vector" = 全天候超清 2D 矢量街图（纯 CPU）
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
    private var lastTilePrefetchOrigin: CLLocationCoordinate2D?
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
        store.preferCellularProvider = { [weak self] in
            self?.isVehicleConnected == true
        }
        store.onTileReady = { [weak self] in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.frameDirty = true
                self.drawAndPushFrameLocked(forceKeyFrame: false)
            }
        }
        store.onTileLog = { [weak self] msg in
            self?.appendLog(msg)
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
            self.drawAndPushFrameLocked(forceKeyFrame: prevDark != self.dark)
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

        let panelBg = isDark ? Self.rgba(0.04, 0.08, 0.14, 0.90) : Self.rgba(1.0, 1.0, 1.0, 0.96)
        let panelBorder = isDark ? Self.rgba(0.45, 0.85, 1.0, 0.26) : Self.rgba(15/255, 23/255, 42/255, 0.24)
        let fgColor = isDark ? Self.rgba(1, 1, 1, 1) : Self.rgba(8/255, 13/255, 22/255, 1.0)
        let mutedColor = isDark ? Self.rgba(0.76, 0.84, 0.92, 1.0) : Self.rgba(46/255, 58/255, 76/255, 1.0)
        let accentColor = isDark ? Self.rgba(0.18, 0.92, 0.72, 1.0) : Self.rgba(0.0, 0.38, 0.78, 1.0)
        let iconChipBg = isDark ? Self.rgba(0.12, 0.84, 0.64, 0.20) : Self.rgba(0.0, 0.42, 0.84, 0.14)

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

    // MARK: - 渲染模式 A：全屏超清 2D 矢量街图（100% 纯 CPU 512px 2×超采样直绘 + 统一玻璃浮卡 HUD，零模糊、零 GPU 风险）

    private func drawZLinkOledVectorFrame(
        cg: CGContext,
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
        let mapBaseBg = dark ? Self.rgba(18/255, 24/255, 34/255, 1) : Self.rgba(203/255, 212/255, 225/255, 1)
        cg.setFillColor(mapBaseBg)
        cg.fill(mapRect)

        // 白天使用更深、更高饱和度的翡翠绿主线确保强光下不泛白，夜间使用高亮青翠绿
        let cyan = dark ? Self.rgba(30/255, 232/255, 168/255, 1) : Self.rgba(0/255, 184/255, 122/255, 1)
        let green = dark ? Self.rgba(34/255, 197/255, 94/255, 1) : Self.rgba(22/255, 163/255, 74/255, 1)
        let amber = Self.rgba(234/255, 88/255, 12/255, 1)
        let blue = Self.rgba(37/255, 99/255, 235/255, 1)

        // 骑手锚点位于全屏偏右下方黄金位置，彻底避开左侧转向与车况浮卡，把前方最宽广视野留给路口和道路
        let landscape = size.width >= size.height
        let anchorX = landscape ? size.width * 0.65 : size.width * 0.50
        let anchorY = landscape ? size.height * 0.66 : size.height * 0.62
        let anchor = CGPoint(x: anchorX, y: anchorY)
        let tileDark = dark
        let aheadMeters = max(175.0, min(400.0, 190.0 + speedVal * 3.6))
        let pixelsPerMeter = (size.height * 0.60) / CGFloat(aheadMeters)

        if !cruise && route.count >= 2 {
            if overview || origin == nil {
                let overviewRect = landscape
                    ? CGRect(x: size.width * 0.41, y: 18, width: size.width * 0.57, height: size.height - 36)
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
            let cruiseAhead = max(200.0, min(440.0, 210.0 + speedVal * 4.0))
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

        // 叠加与前台完全统一的玻璃浮卡 HUD（转向大卡 + 左下车况剩余卡 + 右上动态霓虹车速圆表）
        drawForegroundHudOverlay(cg: cg, size: size, clockStr: clockStr, speedText: speedText, speedVal: speedVal)

        // 右下角清爽比例尺与朝向/锁屏状态胶囊（白天采用强对比深框白底，强光下清晰可读）
        let scaleFactor = min(size.width / 760.0, size.height / 480.0)
        let pillBg = dark ? Self.rgba(0.05, 0.08, 0.14, 0.88) : Self.rgba(1, 1, 1, 0.95)
        let pillBorder = dark ? Self.rgba(0.45, 0.85, 1.0, 0.28) : Self.rgba(15/255, 23/255, 42/255, 0.28)
        let pillText = dark ? Self.rgba(0.95, 0.97, 1.0, 1) : Self.rgba(10/255, 16/255, 28/255, 1)
        let badgeW = 152.0 * scaleFactor
        let badgeH = 30.0 * scaleFactor
        let badgeRect = CGRect(x: size.width - 16 * scaleFactor - badgeW, y: size.height - 16 * scaleFactor - badgeH, width: badgeW, height: badgeH)
        Self.fillRoundedRect(cg: cg, rect: badgeRect, radius: badgeH * 0.5, fill: pillBg, stroke: pillBorder, lineWidth: 1)
        let headingTag = overview ? "全览" : (headingMode == "North" ? "正北朝上" : "车头朝上")
        let statusTag = inBackground ? "● 锁屏 · \(headingTag)" : headingTag
        Self.drawText(cg: cg, statusTag, in: CGRect(x: badgeRect.minX + 6, y: badgeRect.minY + 6 * scaleFactor, width: badgeRect.width - 12, height: badgeH - 10 * scaleFactor), fontSize: max(11, 13 * scaleFactor), bold: true, color: inBackground ? green : pillText, alignment: .center)

        if origin != nil && !overview {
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
        // 高德 scale=2 返回 512×512 高清瓦片（对应 256 逻辑像素，自带 2× 物理像素密度）：
        // 锁定 z ∈ [14, 17]（逻辑倍率目标 1.35×）即可获得 1.48× 超采样锐度，且单屏瓦片数减少 75%，与预热级 17/16 100% 命中！
        var chosenZ = 16
        var bestScore = Double.greatestFiniteMagnitude
        for z in 14...17 {
            let mPerWorldPx = (156_543.03392 * cosLat) / pow(2.0, Double(z))
            let k = Double(pixelsPerMeter) * mPerWorldPx
            let score = abs(log2(max(0.05, k / 1.35)))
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
                let tileWorldX = CGFloat(tx * 256)
                let tileWorldY = CGFloat(ty * 256)
                let drawX = (tileWorldX - centerWorld.x) * worldToCanvas
                let drawY = (tileWorldY - centerWorld.y) * worldToCanvas
                let tileSide = 256.0 * worldToCanvas + 0.8
                if let tileImg = tileStore.tileOrFetch(z: chosenZ, x: tx, y: ty, dark: dark) {
                    cg.saveGState()
                    cg.translateBy(x: drawX, y: drawY + tileSide)
                    cg.scaleBy(x: 1.0, y: -1.0)
                    cg.draw(tileImg, in: CGRect(x: 0, y: 0, width: tileSide, height: tileSide))
                    cg.restoreGState()
                } else if let fallback = tileStore.cachedParentTile(z: chosenZ, x: tx, y: ty, dark: dark),
                          let cropped = fallback.image.cropping(to: fallback.pixelCropRect) {
                    // 目标高清瓦片下载期间，用内存或磁盘中的父级瓦片象限无缝补位，杜绝空白底板
                    cg.saveGState()
                    cg.translateBy(x: drawX, y: drawY + tileSide)
                    cg.scaleBy(x: 1.0, y: -1.0)
                    cg.draw(cropped, in: CGRect(x: 0, y: 0, width: tileSide, height: tileSide))
                    cg.restoreGState()
                }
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

    // MARK: - 沿骑手当前位置前方滚动预缓存 512px 街道瓦片（按行进进度持续向前落盘，不阻塞可见瓦片）

    private func prefetchRouteTilesLocked(force: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        guard let origin = originGcj else { return }
        let movedSinceLast: Double = {
            guard let prev = lastTilePrefetchOrigin else { return 999.0 }
            return CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                .distance(from: CLLocation(latitude: origin.latitude, longitude: origin.longitude))
        }()
        if !force && now - lastTilePrefetchAt < 6.0 && movedSinceLast < 120.0 { return }
        lastTilePrefetchAt = now
        lastTilePrefetchOrigin = origin

        let isDark = dark
        let cosLat = max(0.2, cos(origin.latitude * .pi / 180.0))

        // 找到规划路线中离当前骑手最近的节点，始终从当前位置向“前方”滚动预热，而不再只预热起点附近
        var closestIdx = 0
        if routeGcj.count >= 2 {
            var bestDistSq = Double.greatestFiniteMagnitude
            for (idx, pt) in routeGcj.enumerated() {
                let dx = (pt.longitude - origin.longitude) * cosLat
                let dy = pt.latitude - origin.latitude
                let d2 = dx * dx + dy * dy
                if d2 < bestDistSq {
                    bestDistSq = d2
                    closestIdx = idx
                }
            }
        }

        let zoomConfigs: [(z: Int, aroundRadius: Int, stepMeters: Double, budget: Int)] = [
            (17, 1, 220.0, 24),
            (16, 1, 450.0, 16),
        ]

        for cfg in zoomConfigs {
            let z = cfg.z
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

            // 1) 当前骑手周边立即可见瓦片（3×3 双层父子兜底）
            enqueue(lat: origin.latitude, lon: origin.longitude, radius: cfg.aroundRadius)

            // 2) 从 closestIdx 向前沿路线按物理距离均匀采样（覆盖前方约 4~5 km）
            if routeGcj.count >= 2 && closestIdx < routeGcj.count {
                var accMeters = 0.0
                var lastSampled = routeGcj[closestIdx]
                enqueue(lat: lastSampled.latitude, lon: lastSampled.longitude, radius: 0)
                var idx = closestIdx + 1
                while idx < routeGcj.count && coordsToWarm.count < cfg.budget {
                    let pt = routeGcj[idx]
                    let prev = routeGcj[idx - 1]
                    let dxM = (pt.longitude - prev.longitude) * cosLat * 111_320.0
                    let dyM = (pt.latitude - prev.latitude) * 111_320.0
                    accMeters += hypot(dxM, dyM)
                    if accMeters >= cfg.stepMeters {
                        accMeters = 0
                        lastSampled = pt
                        enqueue(lat: pt.latitude, lon: pt.longitude, radius: 0)
                    }
                    idx += 1
                }
                if let last = routeGcj.last,
                   coordsToWarm.count < cfg.budget,
                   (last.latitude != lastSampled.latitude || last.longitude != lastSampled.longitude) {
                    enqueue(lat: last.latitude, lon: last.longitude, radius: 0)
                }
            }

            for (tx, ty) in coordsToWarm {
                cpuMapTiles.prefetchTile(z: z, x: tx, y: ty, dark: isDark)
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
            // 双层强对比立体导引线（更粗深绿外描边 + 高饱和主线 + 沿线纯白行进方向箭头，白天强光与夜间同样醒目）
            strokePolyline(cg: cg, points: upcomingPts, color: rgba(3/255, 68/255, 48/255, 0.96), lineWidth: 20)
            strokePolyline(cg: cg, points: upcomingPts, color: cyan, lineWidth: 12.0)
            drawRouteDirectionChevrons(cg: cg, points: upcomingPts, bounds: rect, spacing: 52)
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
        let params = ZeehoCastNetHelper.makeListenerTCPParameters()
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
        lastTilePrefetchOrigin = nil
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
/// - 严格串行 NWConnection 蜂窝通道 + Content-Length 秒级完成 + 最大 6 路并发节流（可见瓦片高优插队、沿途预热低优排队）；
/// - 磁盘缓存命中即刻同步出图，杜绝“行进中开屏/锁屏均不画瓦片”与并发 TLS 风暴超时。
private final class OffscreenCpuMapTileStore {
    private struct TileKey: Hashable {
        let z: Int
        let x: Int
        let y: Int
        let dark: Bool
    }

    var onTileReady: (() -> Void)?
    var onTileLog: ((String) -> Void)?
    var preferCellularProvider: (() -> Bool)?

    private let lock = NSLock()
    private var cache: [TileKey: CGImage] = [:]
    private var lruOrder: [TileKey] = []
    private var activeKeys: Set<TileKey> = []
    private var visibleQueue: [TileKey] = []
    private var prefetchQueue: [TileKey] = []
    private var failedAt: [TileKey: CFAbsoluteTime] = [:]
    private let maxCachedTiles = 96
    private let maxConcurrentFetches = 6
    private var notifyScheduled = false

    // 智能双通道成败自适应统计（自动避开不通通道，绝不每张瓦片傻等超时）
    private var cellularConsecutiveFails = 0
    private var urlSessionConsecutiveFails = 0
    private var overrideRoute: String? = nil // "cellular" | "urlsession"
    private var overrideRouteUntil: CFAbsoluteTime = 0
    private var totalNetworkLoaded = 0
    private var totalFailed = 0
    private var loggedFirstLoad = false
    private var lastFailLogAt: CFAbsoluteTime = 0

    // 严格串行队列供 NWConnection 使用（苹果 Network.framework 要求 NWConnection 队列必须串行，杜绝并发数据竞争！）
    private let cellularQueue = DispatchQueue(label: "io.github.Tam.zeehocoui.navtiles.cellular", qos: .utility)

    private let diskCacheDir: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("ZeehoNavTilesV2", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 4.5
        cfg.timeoutIntervalForResource = 8.0
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.allowsCellularAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        cfg.allowsExpensiveNetworkAccess = true
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: cfg)
    }()

    /// 当前屏幕可见瓦片请求：内存命中直接返回；磁盘命中同步解码入内存秒出图；未命中则高优插队拉取
    func tileOrFetch(z: Int, x: Int, y: Int, dark: Bool) -> CGImage? {
        let key = TileKey(z: z, x: x, y: y, dark: dark)
        lock.lock()
        if let hit = cache[key] {
            touchLRULocked(key)
            lock.unlock()
            return hit
        }
        lock.unlock()

        // 磁盘缓存命中直接同步解码并入 RAM LRU（2~4ms），首帧即刻出完整道路，彻底告别异步返回 nil 闪灰板
        if let diskData = readRawFromDisk(z: z, x: x, y: y),
           let decoded = Self.decodeAndStyleTile(data: diskData, dark: dark) {
            storeTile(decoded, for: key, triggerNotify: false)
            return decoded
        }

        enqueueNetworkFetch(key: key, isVisible: true)
        return nil
    }

    /// 沿途低优先级预热：仅确保原始 PNG 落盘缓存（若磁盘已有则零开销直接跳过，既不占用并发槽也不挤爆内存 LRU）
    func prefetchTile(z: Int, x: Int, y: Int, dark: Bool) {
        let key = TileKey(z: z, x: x, y: y, dark: dark)
        lock.lock()
        let inRam = cache[key] != nil
        lock.unlock()
        if inRam || hasDiskCache(z: z, x: x, y: y) { return }
        enqueueNetworkFetch(key: key, isVisible: false)
    }

    /// 向上查找 1~2 级父瓦片（优先内存，其次磁盘同步补位），返回子象限像素裁剪区域，杜绝新区域瓦片下载期间白板
    func cachedParentTile(z: Int, x: Int, y: Int, dark: Bool) -> (image: CGImage, pixelCropRect: CGRect)? {
        for delta in 1...2 {
            let pz = z - delta
            guard pz >= 12 else { break }
            let px = x >> delta
            let py = y >> delta
            let pKey = TileKey(z: pz, x: px, y: py, dark: dark)
            lock.lock()
            var found = cache[pKey]
            lock.unlock()
            if found == nil, delta == 1,
               let diskData = readRawFromDisk(z: pz, x: px, y: py),
               let decoded = Self.decodeAndStyleTile(data: diskData, dark: dark) {
                storeTile(decoded, for: pKey, triggerNotify: false)
                found = decoded
            }
            if let img = found {
                let divisor = 1 << delta
                let subX = x - (px << delta)
                let subY = y - (py << delta)
                let cellW = CGFloat(img.width) / CGFloat(divisor)
                let cellH = CGFloat(img.height) / CGFloat(divisor)
                let cropRect = CGRect(
                    x: floor(CGFloat(subX) * cellW),
                    y: floor(CGFloat(subY) * cellH),
                    width: max(1, ceil(cellW)),
                    height: max(1, ceil(cellH))
                )
                return (img, cropRect)
            }
        }
        return nil
    }

    func clearPending() {
        lock.lock()
        visibleQueue.removeAll(keepingCapacity: false)
        prefetchQueue.removeAll(keepingCapacity: false)
        failedAt.removeAll(keepingCapacity: false)
        cellularConsecutiveFails = 0
        urlSessionConsecutiveFails = 0
        overrideRoute = nil
        overrideRouteUntil = 0
        loggedFirstLoad = false
        totalNetworkLoaded = 0
        totalFailed = 0
        lock.unlock()
    }

    private func touchLRULocked(_ key: TileKey) {
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)
    }

    private func enqueueNetworkFetch(key: TileKey, isVisible: Bool) {
        var toLaunch: [TileKey] = []
        lock.lock()
        let now = CFAbsoluteTimeGetCurrent()
        if cache[key] != nil || activeKeys.contains(key) {
            lock.unlock()
            return
        }
        if let lastFail = failedAt[key], now - lastFail < 4.0 {
            lock.unlock()
            return
        }
        if isVisible {
            if let pIdx = prefetchQueue.firstIndex(of: key) {
                prefetchQueue.remove(at: pIdx)
            }
            if let vIdx = visibleQueue.firstIndex(of: key) {
                visibleQueue.remove(at: vIdx)
            }
            visibleQueue.append(key)
            // 可见队列只保留最近 24 张，防止高速行驶时旧视野瓦片占住队首
            if visibleQueue.count > 24 {
                visibleQueue.removeFirst(visibleQueue.count - 24)
            }
        } else {
            if !visibleQueue.contains(key) && !prefetchQueue.contains(key) {
                prefetchQueue.append(key)
                if prefetchQueue.count > 44 {
                    prefetchQueue.removeFirst(prefetchQueue.count - 44)
                }
            }
        }
        toLaunch = popNextBatchLocked()
        lock.unlock()

        for nextKey in toLaunch {
            startSingleTileFetch(key: nextKey)
        }
    }

    private func popNextBatchLocked() -> [TileKey] {
        var batch: [TileKey] = []
        while activeKeys.count < maxConcurrentFetches {
            let next: TileKey?
            if !visibleQueue.isEmpty {
                // 最新请求到的可见瓦片最先拉取（LIFO），让当前脚下视野瞬间出图
                next = visibleQueue.removeLast()
            } else if !prefetchQueue.isEmpty {
                next = prefetchQueue.removeFirst()
            } else {
                next = nil
            }
            guard let key = next else { break }
            if cache[key] != nil || activeKeys.contains(key) { continue }
            activeKeys.insert(key)
            batch.append(key)
        }
        return batch
    }

    private func releaseSlotAndDrain(for key: TileKey) {
        var toLaunch: [TileKey] = []
        lock.lock()
        activeKeys.remove(key)
        toLaunch = popNextBatchLocked()
        lock.unlock()

        for nextKey in toLaunch {
            startSingleTileFetch(key: nextKey)
        }
    }

    private func diskFileURL(z: Int, x: Int, y: Int) -> URL? {
        diskCacheDir?.appendingPathComponent("t_\(z)_\(x)_\(y).png", isDirectory: false)
    }

    private func hasDiskCache(z: Int, x: Int, y: Int) -> Bool {
        guard let url = diskFileURL(z: z, x: x, y: y),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? NSNumber else { return false }
        return sz.intValue > 120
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

    /// 识别当前是否关联在车机无外网本地热点（如 192.168.9.x / 192.168.43.x / 192.168.49.x 等）
    private static func isLikelyVehicleHotspotIP() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            let ifa = ptr.pointee
            if ifa.ifa_addr?.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ifa.ifa_name)
                if name == "en0" || name == "en1" {
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(ifa.ifa_addr, socklen_t(ifa.ifa_addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: hostBuf)
                        if ip.hasPrefix("192.168.9.") || ip.hasPrefix("192.168.43.") || ip.hasPrefix("192.168.49.")
                            || ip.hasPrefix("192.168.5.") || ip.hasPrefix("192.168.10.") || ip.hasPrefix("192.168.100.") {
                            return true
                        }
                    }
                }
            }
            cursor = ifa.ifa_next
        }
        return false
    }

    private func shouldPreferCellularFirst() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let overrideName = (now < overrideRouteUntil) ? overrideRoute : nil
        lock.unlock()
        if let overrideName {
            return overrideName == "cellular"
        }
        return (preferCellularProvider?() == true) || Self.isLikelyVehicleHotspotIP()
    }

    private func recordRouteOutcome(route: String, success: Bool, z: Int) {
        var logMsg: String?
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if success {
            totalNetworkLoaded += 1
            if route == "cellular" {
                cellularConsecutiveFails = 0
                if urlSessionConsecutiveFails >= 2 {
                    overrideRoute = "cellular"
                    overrideRouteUntil = now + 30.0
                }
            } else {
                urlSessionConsecutiveFails = 0
                if cellularConsecutiveFails >= 2 {
                    overrideRoute = "urlsession"
                    overrideRouteUntil = now + 30.0
                }
            }
            let routeLabel = (route == "cellular") ? "蜂窝直连" : "系统网络"
            if !loggedFirstLoad {
                loggedFirstLoad = true
                logMsg = "矢量街道瓦片已连网加载（\(routeLabel) · z\(z)）"
            } else if totalNetworkLoaded % 25 == 0 {
                logMsg = "矢量街道瓦片持续更新中（\(routeLabel) · 累计 \(totalNetworkLoaded) 张）"
            }
        } else {
            if route == "cellular" {
                cellularConsecutiveFails += 1
            } else {
                urlSessionConsecutiveFails += 1
            }
        }
        lock.unlock()
        if let logMsg {
            onTileLog?(logMsg)
        }
    }

    private func tileEndpoint(key: TileKey, fallback: Bool) -> (host: String, path: String) {
        let hostIdx = ((key.x &+ key.y) & 3) + 1
        if !fallback {
            // 高德 GCJ-02 512px 高清中文街道瓦片（道路边界清晰、中文路名锐利、与导航坐标 1:1 对齐）
            return ("webrd0\(hostIdx).is.autonavi.com", "/appmaptile?lang=zh_cn&size=1&scale=2&style=8&x=\(key.x)&y=\(key.y)&z=\(key.z)")
        } else {
            return ("wprd0\(hostIdx).is.autonavi.com", "/appmaptile?x=\(key.x)&y=\(key.y)&z=\(key.z)&lang=zh_cn&size=1&scl=1&style=7")
        }
    }

    /// 单张瓦片完整下载状态机：数学上保证无论走哪条分支、成功或失败，精确释放一次并发槽位，绝不泄漏或卡死队列
    private func startSingleTileFetch(key: TileKey) {
        let slotLock = NSLock()
        var slotFinished = false
        let finishSlot: () -> Void = { [weak self] in
            slotLock.lock()
            if slotFinished {
                slotLock.unlock()
                return
            }
            slotFinished = true
            slotLock.unlock()
            self?.releaseSlotAndDrain(for: key)
        }

        let acceptData: (Data, String) -> Bool = { [weak self] data, route in
            guard let self, data.count > 120,
                  let decoded = Self.decodeAndStyleTile(data: data, dark: key.dark) else { return false }
            self.writeRawToDisk(data, z: key.z, x: key.x, y: key.y)
            self.recordRouteOutcome(route: route, success: true, z: key.z)
            self.storeTile(decoded, for: key, triggerNotify: true)
            finishSlot()
            return true
        }

        let failTile: () -> Void = { [weak self] in
            guard let self else { return }
            self.markFailed(key)
            finishSlot()
        }

        let primary = tileEndpoint(key: key, fallback: false)
        let secondary = tileEndpoint(key: key, fallback: true)
        let preferCell = shouldPreferCellularFirst()

        if preferCell {
            // 车机热点模式：优先串行强制蜂窝直连 -> 失败立即兜底 URLSession -> 再换 wprd 备用节点走蜂窝
            fetchTileOverCellularNW(host: primary.host, path: primary.path) { [weak self] cellData in
                guard let self else { finishSlot(); return }
                if let cellData, acceptData(cellData, "cellular") { return }
                self.recordRouteOutcome(route: "cellular", success: false, z: key.z)
                self.fetchTileOnceViaURLSession(host: primary.host, path: primary.path) { [weak self] urlData in
                    guard let self else { finishSlot(); return }
                    if let urlData, acceptData(urlData, "urlsession") { return }
                    self.recordRouteOutcome(route: "urlsession", success: false, z: key.z)
                    self.fetchTileOverCellularNW(host: secondary.host, path: secondary.path) { cellFb in
                        if let cellFb, acceptData(cellFb, "cellular") { return }
                        failTile()
                    }
                }
            }
        } else {
            // 普通网络模式：优先系统 URLSession -> 失败立即切强制蜂窝直连 -> 再换 wprd 备用节点
            fetchTileOnceViaURLSession(host: primary.host, path: primary.path) { [weak self] urlData in
                guard let self else { finishSlot(); return }
                if let urlData, acceptData(urlData, "urlsession") { return }
                self.recordRouteOutcome(route: "urlsession", success: false, z: key.z)
                self.fetchTileOverCellularNW(host: primary.host, path: primary.path) { [weak self] cellData in
                    guard let self else { finishSlot(); return }
                    if let cellData, acceptData(cellData, "cellular") { return }
                    self.recordRouteOutcome(route: "cellular", success: false, z: key.z)
                    self.fetchTileOnceViaURLSession(host: secondary.host, path: secondary.path) { urlFb in
                        if let urlFb, acceptData(urlFb, "urlsession") { return }
                        failTile()
                    }
                }
            }
        }
    }

    private func fetchTileOnceViaURLSession(host: String, path: String, completion: @escaping (Data?) -> Void) {
        guard let url = URL(string: "https://\(host)\(path)") else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4.5
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: req) { data, response, error in
            let httpOK = (response as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
            if error == nil, httpOK, let data, data.count > 120 {
                completion(data)
            } else {
                completion(nil)
            }
        }
        task.resume()
    }

    /// 强绑蜂窝网络（4G/5G）的严格串行 HTTPS/1.1 瓦片直连通道：
    /// - 所有回调串行运行在 `cellularQueue`，彻底杜绝并发写入崩溃与状态错乱；
    /// - 边收包边解析 `Content-Length`，收齐字节瞬间完成关闭，绝不傻等运营商 TCP FIN；
    /// - `.waiting` 超过 1.2 秒快速失败回退，整体超时 4.5 秒。
    private func fetchTileOverCellularNW(host: String, path: String, completion: @escaping (Data?) -> Void) {
        let params = NWParameters.tls
        params.requiredInterfaceType = .cellular
        params.prohibitedInterfaceTypes = [.wifi]
        guard let port = NWEndpoint.Port(rawValue: 443) else {
            completion(nil)
            return
        }
        let q = cellularQueue
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        var done = false
        var reachedReady = false
        var received = Data()
        var parsedHeaderEnd: Int? = nil
        var expectedContentLength: Int? = nil
        var isChunked = false
        var statusOK = false
        let headerSeparator = Data([0x0D, 0x0A, 0x0D, 0x0A])

        let finish: (Data?) -> Void = { result in
            if done { return }
            done = true
            conn.stateUpdateHandler = nil
            conn.cancel()
            DispatchQueue.global(qos: .userInitiated).async {
                completion(result)
            }
        }

        func inspectHeaderIfNeeded() -> Bool {
            if parsedHeaderEnd != nil { return statusOK }
            guard let sepRange = received.range(of: headerSeparator) else { return true }
            let headerData = received[received.startIndex..<sepRange.lowerBound]
            guard let headerText = String(data: headerData, encoding: .isoLatin1) else { return false }
            let lines = headerText.components(separatedBy: "\r\n")
            guard let statusLine = lines.first, statusLine.contains(" 200") else { return false }
            statusOK = true
            parsedHeaderEnd = sepRange.upperBound
            for line in lines.dropFirst() {
                let lower = line.lowercased()
                if lower.hasPrefix("content-length:") {
                    let rawVal = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    expectedContentLength = Int(rawVal)
                } else if lower.hasPrefix("transfer-encoding:") && lower.contains("chunked") {
                    isChunked = true
                }
            }
            return true
        }

        func pumpReceive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { chunk, _, isComplete, error in
                if done { return }
                if let chunk, !chunk.isEmpty {
                    received.append(chunk)
                    if received.count > 512 * 1024 {
                        finish(nil)
                        return
                    }
                    if !inspectHeaderIfNeeded() {
                        finish(nil)
                        return
                    }
                    if let bodyStart = parsedHeaderEnd, !isChunked, let expectedLen = expectedContentLength {
                        let bodyCount = received.count - bodyStart
                        if bodyCount >= expectedLen {
                            let endIdx = min(received.count, bodyStart + expectedLen)
                            let body = Data(received[bodyStart..<endIdx])
                            finish(body.count > 120 ? body : nil)
                            return
                        }
                    }
                }
                if isComplete || error != nil {
                    finish(Self.extractHttpImageBody(from: received))
                    return
                }
                pumpReceive()
            }
        }

        conn.stateUpdateHandler = { state in
            if done { return }
            switch state {
            case .ready:
                reachedReady = true
                let requestText = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)\r\nAccept: image/png,image/*,*/*\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(requestText.utf8), completion: .contentProcessed { sendErr in
                    if done { return }
                    if sendErr != nil {
                        finish(nil)
                        return
                    }
                    pumpReceive()
                })
            case .waiting:
                // 若蜂窝不可用卡在 waiting，1.2 秒快速放弃让位给兜底通道
                q.asyncAfter(deadline: .now() + 1.2) {
                    if !done && !reachedReady {
                        finish(nil)
                    }
                }
            case .failed, .cancelled:
                finish(nil)
            default:
                break
            }
        }

        conn.start(queue: q)
        q.asyncAfter(deadline: .now() + 4.5) {
            finish(nil)
        }
    }

    private static func extractHttpImageBody(from raw: Data) -> Data? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let sepRange = raw.range(of: separator) else { return nil }
        let headerData = raw[raw.startIndex..<sepRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .isoLatin1) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, statusLine.contains(" 200") else { return nil }
        let isChunked = lines.contains { $0.lowercased().hasPrefix("transfer-encoding:") && $0.lowercased().contains("chunked") }
        let bodyRaw = Data(raw[sepRange.upperBound..<raw.endIndex])
        let body = isChunked ? decodeHttpChunkedBody(bodyRaw) : bodyRaw
        return body.count > 120 ? body : nil
    }

    private static func decodeHttpChunkedBody(_ raw: Data) -> Data {
        var out = Data()
        let crlf = Data([0x0D, 0x0A])
        var cursor = raw.startIndex
        while cursor < raw.endIndex {
            guard let lineEnd = raw.range(of: crlf, options: [], in: cursor..<raw.endIndex) else { break }
            let sizeLine = String(data: raw[cursor..<lineEnd.lowerBound], encoding: .ascii)?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let chunkSize = Int(sizeLine, radix: 16) else { break }
            if chunkSize == 0 { break }
            let dataStart = lineEnd.upperBound
            let dataEnd = raw.index(dataStart, offsetBy: chunkSize, limitedBy: raw.endIndex) ?? raw.endIndex
            out.append(raw[dataStart..<dataEnd])
            cursor = raw.index(dataEnd, offsetBy: 2, limitedBy: raw.endIndex) ?? raw.endIndex
        }
        return out
    }

    private func markFailed(_ key: TileKey) {
        var logMsg: String?
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        failedAt[key] = now
        totalFailed += 1
        if totalFailed >= 3 && (now - lastFailLogAt >= 15.0) {
            lastFailLogAt = now
            logMsg = "矢量瓦片拉取暂遇阻（累计失败 \(totalFailed) 张，请确认已开启蜂窝数据，正自动重试）"
        }
        lock.unlock()
        if let logMsg {
            onTileLog?(logMsg)
        }
    }

    private func storeTile(_ image: CGImage, for key: TileKey, triggerNotify: Bool) {
        var shouldNotify = false
        lock.lock()
        failedAt.removeValue(forKey: key)
        cache[key] = image
        touchLRULocked(key)
        while lruOrder.count > maxCachedTiles {
            let evicted = lruOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        if triggerNotify && !notifyScheduled {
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

    /// 纯 CPU ImageIO 512px 高清解码 + 车规户外强光双模式调色：
    /// - 白天模式 (dark=false)：彻底告别原图灰白泛白，压深街区为冷石岩灰 (#CBD4E1)、强化路缘灰线、保持纯白道路 (#FFFFFF)、加黑墨色中文路名，烈日强光下 8× 清晰对比！
    /// - 夜间模式 (dark=true)：纯净深曜蓝底面 (#121822) + 高亮银白道路 (#A4B8D6) + 暖金主干道 + 纯白路名，白天反光或夜间骑行皆一眼看清。
    private static func decodeAndStyleTile(data: Data, dark: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }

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
            if dark {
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
                        outG = 46 + (b - 150) / 10
                        outB = 82 + (b - 150) / 8
                    } else if chroma >= 14 && g >= r + 6 && g >= b + 4 && lum > 155 {
                        // 公园/绿化带 -> 自然深森绿
                        outR = 20
                        outG = 54
                        outB = 40
                    } else if chroma >= 38 && r > 185 && g > 125 && b < 170 {
                        // 高速路/城市主干道（黄/橙色）-> 高亮车规暖金，日光反光下依然醒目
                        let boost = min(255, max(0, lum))
                        outR = 156 + (boost * 92) / 255
                        outG = 116 + (boost * 76) / 255
                        outB = 44 + (boost * 32) / 255
                    } else if chroma >= 45 && r > 185 && g < 145 && b < 145 {
                        // 红色标记/环线 -> 清晰暖红
                        outR = 224
                        outG = 92
                        outB = 92
                    } else {
                        // 高亮银白道路 (#A4B8D6) vs 深曜蓝街区 (#121822..#1C2432) + 纯白中文路名 (#FFFFFF)
                        if lum >= 241 {
                            let t = min(14, lum - 241) // 0...14 平滑抗锯齿
                            outR = 46 + (t * 118) / 14
                            outG = 58 + (t * 126) / 14
                            outB = 76 + (t * 138) / 14
                        } else if lum >= 192 {
                            let t = lum - 192 // 0...48
                            outR = 18 + (t * 12) / 49
                            outG = 24 + (t * 14) / 49
                            outB = 34 + (t * 18) / 49
                        } else {
                            let inv = 192 - lum // 0...192
                            outR = 40 + (inv * 215) / 192
                            outG = 48 + (inv * 207) / 192
                            outB = 60 + (inv * 195) / 192
                        }
                    }

                    ptr[i] = UInt8(max(0, min(255, outR)))
                    ptr[i + 1] = UInt8(max(0, min(255, outG)))
                    ptr[i + 2] = UInt8(max(0, min(255, outB)))
                    ptr[i + 3] = 255
                    i += 4
                }
            } else {
                // 白天户外强光车规高对比调色：白路纯白、街区冷石岩灰、路缘清晰描边、中文路名深墨黑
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

                    if chroma >= 20 && b > r + 14 && b >= g {
                        // 水系加深为清晰天蓝，不再惨白
                        outR = max(72, r - 64)
                        outG = max(144, g - 34)
                        outB = min(250, b + 4)
                    } else if chroma >= 12 && g >= r + 5 && g >= b + 4 && lum > 135 {
                        // 公园/绿地增强为饱满嫩绿
                        outR = max(132, r - 48)
                        outG = max(188, g - 24)
                        outB = max(126, b - 46)
                    } else if chroma >= 30 && r > 180 && g > 120 && b < 185 {
                        // 城市主干道/快速路（黄/橙色）增强饱和度与对比度，烈日下一眼识别主路
                        outR = min(252, r + 4)
                        outG = max(122, g - 42)
                        outB = max(24, b - 78)
                    } else if chroma >= 42 && r > 175 && g < 150 && b < 150 {
                        // 红色标识/环线加浓
                        outR = min(232, r)
                        outG = max(48, g - 36)
                        outB = max(48, b - 36)
                    } else {
                        if lum >= 247 {
                            // 白色道路保持纯白高亮 (#FFFFFF)
                            let t = min(8, lum - 247)
                            outR = 232 + (t * 23) / 8
                            outG = 236 + (t * 19) / 8
                            outB = 242 + (t * 13) / 8
                        } else if lum >= 225 {
                            // 街区/土地/建筑底面压深至冷石岩灰 (#CBD4E1)，与白路形成 8× 强光反差！
                            let t = lum - 225 // 0...21
                            outR = 194 + (t * 14) / 22
                            outG = 204 + (t * 13) / 22
                            outB = 218 + (t * 12) / 22
                        } else if lum >= 190 {
                            // 道路边缘描边加深至冷钢灰 (#9AA7BA)，清晰勾勒每一条小路与路口
                            let t = lum - 190 // 0...34
                            outR = 142 + (t * 36) / 35
                            outG = 152 + (t * 36) / 35
                            outB = 168 + (t * 36) / 35
                        } else {
                            // 中文路名与标注压黑为锐利深墨黑 (#0D1524 ~ #3A475A)
                            outR = (lum * 56) / 190 + 10
                            outG = (lum * 64) / 190 + 16
                            outB = (lum * 76) / 190 + 26
                        }
                    }

                    ptr[i] = UInt8(max(0, min(255, outR)))
                    ptr[i + 1] = UInt8(max(0, min(255, outG)))
                    ptr[i + 2] = UInt8(max(0, min(255, outB)))
                    ptr[i + 3] = 255
                    i += 4
                }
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
    private var outputWidth = 1024
    private var outputHeight = 600
    private var configuredBitrateBps = 1_750_000
    private var configuredFpsCap = 30
    private var configuredRoute = "auto" // "auto" | "passthrough" | "reencode"
    private var currentBufferDepth = 6
    private var adaptiveBufferEnabled = true
    private var handlebarMode = "carPlay" // "carPlay" | "music"
    private var isAppInBackground = false
    private var fallbackToPassthrough = false
    private var sessionStartedAt: CFAbsoluteTime = 0
    private var sessionHadJump = false
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var encoderSession: VTCompressionSession?
    private var transferSession: VTPixelTransferSession?
    private var inFlightEncodes = 0
    private var lastDecodedPixelBuffer: CVPixelBuffer?
    private var decodedPixelSeq: UInt64 = 0
    private var lastEncodedPixelSeq: UInt64 = 0
    private var lastOnDemandEncodeAt: CFAbsoluteTime = 0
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
            self.currentBufferDepth = max(4, min(12, quality.bufferDepth))
            self.adaptiveBufferEnabled = quality.adaptive
            self.handlebarMode = quality.handlebarMode
            self.fallbackToPassthrough = false
            self.sessionStartedAt = CFAbsoluteTimeGetCurrent()
            self.sessionHadJump = false
            self.targetWidth = max(320, (width / 2) * 2)
            self.targetHeight = max(240, (height / 2) * 2)
            self.targetIPOverride = targetIPOverride
            self.onLog = onLog
            self.onConnectionState = onConnectionState
            self.onKeyframeRequested = onKeyframeRequested
            // 共享 CarPlayDecodedFrameHub 单一完整无丢帧解码管线：
            // 杜绝手机端+仪表端重复解码抢资源，更彻底消除解码前丢弃 P 帧造成的宏块拖影！
            CarPlayDecodedFrameHub.shared.setDecodedFrameSink { [weak self] buffer in
                self?.enqueueDecodedPixelBuffer(buffer)
            }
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
    /// - 始终缓存最新 SPS/PPS 供直通模式或锁屏自动切直通即时使用；
    /// - 直通模式下直接封装纯净 Annex-B 推给极核仪表；
    /// - 重编码模式下绝不在此处丢弃压缩 P 帧，由 `CarPlayDecodedFrameHub` 单一完整解码后通过
    ///   `enqueueDecodedPixelBuffer` 经仪表拉帧节拍按需编码，从根源消灭参考帧断裂拖影！
    func enqueueH264(accessUnit: Data, isKeyFrame: Bool) {
        guard !accessUnit.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let active = self._running
            self.stateLock.unlock()
            guard active else { return }

            let units = (try? AnnexB.units(in: accessUnit)) ?? []
            var pictureUnits: [Data] = []
            var hasIDR = false
            for unit in units {
                guard let first = unit.first else { continue }
                let nalType = first & 0x1F
                if nalType == 7 {
                    self.cachedSps = unit
                } else if nalType == 8 {
                    self.cachedPps = unit
                } else if nalType == 5 {
                    hasIDR = true
                    pictureUnits.append(unit)
                } else if nalType == 1 {
                    pictureUnits.append(unit)
                }
            }
            guard !pictureUnits.isEmpty else { return }

            let effectiveIsKey = isKeyFrame || hasIDR
            if self.isUsingPassthroughLocked() {
                self.enqueuePassthroughLocked(pictureUnits: pictureUnits, isKey: effectiveIsKey)
            }
        }
    }

    private func enqueuePassthroughLocked(pictureUnits: [Data], isKey: Bool) {
        var packet = Data()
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
            let usingPassthrough = isUsingPassthroughLocked()
            if usingPassthrough && adaptiveBufferEnabled && currentBufferDepth < 12 {
                currentBufferDepth = min(12, currentBufferDepth + 1)
                let newDepth = currentBufferDepth
                onLog?("检测到直通画面缓冲跳帧，已自适应加深至 \(newDepth) 帧")
                Task { @MainActor in
                    _ = ProjectionSettingsStore.shared.recordAdaptiveJump()
                }
            }
            if isKey {
                frameQueue.append((data: output, isKey: true))
            } else {
                waitingForIDR = true
                forceNextKeyFrame = true
                if !usingPassthrough, let lastBuf = lastDecodedPixelBuffer, inFlightEncodes == 0 {
                    encodePixelBufferLocked(lastBuf, forceKeyFrame: true)
                } else {
                    onKeyframeRequested?()
                }
                return
            }
        } else {
            frameQueue.append((data: output, isKey: isKey))
        }
        flushPendingDataPullLocked()
    }

    private func isUsingPassthroughLocked() -> Bool {
        switch configuredRoute {
        case "passthrough": return true
        case "reencode": return false
        default: return isAppInBackground || fallbackToPassthrough
        }
    }

    /// 仪表拉帧驱动（Pull-Driven）按需编码：
    /// 仅当车机真实发出 0x72 拉帧且本地存在更新鲜的解码帧时，才触发一次硬件 H.264 编码，
    /// 彻底消灭异步推送队列积压（如 22 帧延迟）与丢弃 P 帧造成的宏块拖影！
    private func servicePendingPullOnDemandLocked() {
        guard mediaStarted, pendingDataPulls > 0, frameQueue.isEmpty, inFlightEncodes == 0 else { return }
        guard !isUsingPassthroughLocked() else { return }
        guard let buf = lastDecodedPixelBuffer else { return }
        let needFirstOrKey = !sentFirstFrame || waitingForIDR || forceNextKeyFrame
        let hasFreshFrame = (decodedPixelSeq != lastEncodedPixelSeq)
        guard needFirstOrKey || hasFreshFrame else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let minInterval = 1.0 / Double(max(15, configuredFpsCap))
        if !needFirstOrKey && (now - lastOnDemandEncodeAt) < (minInterval * 0.85) {
            let waitMs = max(4, Int(((minInterval * 0.90) - (now - lastOnDemandEncodeAt)) * 1000.0))
            queue.asyncAfter(deadline: .now() + .milliseconds(waitMs)) { [weak self] in
                self?.servicePendingPullOnDemandLocked()
            }
            return
        }
        lastEncodedPixelSeq = decodedPixelSeq
        lastOnDemandEncodeAt = now
        encodePixelBufferLocked(buf, forceKeyFrame: needFirstOrKey)
    }

    private func createEncoderLocked(width: Int, height: Int) {
        if let enc = encoderSession {
            VTCompressionSessionInvalidate(enc)
            encoderSession = nil
        }
        inFlightEncodes = 0
        outputWidth = max(320, (width / 2) * 2)
        outputHeight = max(240, (height / 2) * 2)
        let imageAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: outputWidth,
            kCVPixelBufferHeightKey: outputHeight,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(outputWidth),
            height: Int32(outputHeight),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: imageAttrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: carPlayBridgeEncodeOutput,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            onLog?("极核 CarPlay H.264 编码器初始化失败 (\(status))")
            return
        }
        // 留 1.5 倍瞬时码率余量吸收每秒 1 次的 IDR 关键帧峰值（上限 12 Mbps），杜绝关键帧吃光预算导致 P 帧饿死拖影！
        let bytesPerSecLimit = max(180_000, min(configuredBitrateBps * 3 / 2, 12_000_000) / 8)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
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
        // 核心提速：使用苹果专用硬件视频缩放器 VTPixelTransferSession（<0.4ms/帧，比软件 CoreImage 快 200 倍且零后台 GPU 限制），根治 1216×712/1408×824 CarPlay 卡屏！
        if transferSession == nil {
            var ts: VTPixelTransferSession?
            if VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &ts) == noErr, let ts {
                VTSessionSetProperty(ts, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
                transferSession = ts
            }
        }
        if let ts = transferSession, VTPixelTransferSessionTransferImage(ts, from: source, to: dest) == noErr {
            CVBufferSetAttachment(dest, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(dest, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(dest, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            return dest
        }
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
        // 按需拉帧驱动下严格保持最多 1 帧在编，确保严格单帧顺序输出、零队列积压与拖影
        guard inFlightEncodes < 1 else {
            if forceKeyFrame { forceNextKeyFrame = true }
            return
        }
        guard let scaled = scaledBufferLocked(from: pixelBuffer) else { return }
        let needKey = forceKeyFrame || forceNextKeyFrame || waitingForIDR
        if needKey { forceNextKeyFrame = false }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let props: CFDictionary? = needKey ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary) : nil
        inFlightEncodes += 1
        let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: scaled, presentationTimeStamp: pts, duration: CMTime(value: 1, timescale: Int32(max(15, configuredFpsCap))), frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status != noErr {
            inFlightEncodes = max(0, inFlightEncodes - 1)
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

    func enqueueDecodedPixelBuffer(_ imageBuffer: CVPixelBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let active = self._running
            self.stateLock.unlock()
            guard active else { return }
            self.lastDecodedPixelBuffer = imageBuffer
            self.decodedPixelSeq &+= 1
            guard !self.isUsingPassthroughLocked() else { return }
            let isFirst = !self.hasReceivedCarPlayVideo
            self.hasReceivedCarPlayVideo = true
            if isFirst {
                self.onLog?("已收到 CarPlay 完整解码画面，按车机拉帧节拍零缓冲实时直推 \(self.outputWidth)×\(self.outputHeight)")
                self.onConnectionState?(true, "极核仪表正在实时显示 CarPlay · 车把按键已生效")
            }
            // 按需拉帧驱动编码：仅在仪表已拉帧时编码最新未压缩帧，绝不丢弃压缩 P 帧也不积压队列
            self.servicePendingPullOnDemandLocked()
        }
    }

    fileprivate func handleEncodedCarPlayFrame(_ sample: CMSampleBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inFlightEncodes = max(0, self.inFlightEncodes - 1)
            guard CMSampleBufferDataIsReady(sample) else {
                self.servicePendingPullOnDemandLocked()
                return
            }
            guard let block = CMSampleBufferGetDataBuffer(sample) else {
                self.servicePendingPullOnDemandLocked()
                return
            }
            var total = 0
            var lengthAtOffset = 0
            var pointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &total, dataPointerOut: &pointer) == noErr, let pointer else {
                self.servicePendingPullOnDemandLocked()
                return
            }
            var rawAnnexB = Data()
            var hasSPS = false
            var hasPPS = false
            let bytes = UnsafeRawBufferPointer(start: pointer, count: total)
            var offset = 0
            while offset + 4 <= total {
                let b0 = UInt32(bytes[offset])
                let b1 = UInt32(bytes[offset + 1])
                let b2 = UInt32(bytes[offset + 2])
                let b3 = UInt32(bytes[offset + 3])
                let uLen = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
                offset += 4
                guard uLen > 0, uLen <= UInt32(total - offset) else {
                    self.servicePendingPullOnDemandLocked()
                    return
                }
                let length = Int(uLen)
                let nalType = bytes[offset] & 0x1F
                if nalType == 7 { hasSPS = true }
                if nalType == 8 { hasPPS = true }
                rawAnnexB.append(contentsOf: [0, 0, 0, 1])
                rawAnnexB.append(contentsOf: bytes[offset..<(offset + length)])
                offset += length
            }
            guard !rawAnnexB.isEmpty else {
                self.servicePendingPullOnDemandLocked()
                return
            }
            var isKey = false
            var ps = Data()
            if let desc = CMSampleBufferGetFormatDescription(sample), CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_H264 {
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
                    isKey = true
                    if !hasSPS || !hasPPS {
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
            }
            var output = Data()
            if isKey && !ps.isEmpty { output.append(ps) }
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
        let params = ZeehoCastNetHelper.makeListenerTCPParameters()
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
        let usingPassthrough = isUsingPassthroughLocked()
        if !usingPassthrough, (waitingForIDR || !sentFirstFrame), let lastBuf = lastDecodedPixelBuffer, inFlightEncodes == 0 {
            encodePixelBufferLocked(lastBuf, forceKeyFrame: true)
        }
        guard pullIdleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pullIdleTimer?.cancel()
            self.pullIdleTimer = nil
            guard self.mediaStarted, self.pendingDataPulls > 0, self.frameQueue.isEmpty, let conn = self.pendingDataConnection else { return }
            let passthroughNow = self.isUsingPassthroughLocked()
            if !passthroughNow, (self.waitingForIDR || !self.sentFirstFrame), let lastBuf = self.lastDecodedPixelBuffer, self.inFlightEncodes == 0 {
                self.encodePixelBufferLocked(lastBuf, forceKeyFrame: true)
            }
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
            servicePendingPullOnDemandLocked()
            if pendingDataPulls > 0 && frameQueue.isEmpty {
                scheduleCarPlayPullIdleKeepaliveLocked()
            }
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
        CarPlayDecodedFrameHub.shared.setDecodedFrameSink(nil)
        if let enc = encoderSession {
            VTCompressionSessionInvalidate(enc)
            encoderSession = nil
        }
        if let ts = transferSession {
            VTPixelTransferSessionInvalidate(ts)
            transferSession = nil
        }
        inFlightEncodes = 0
        lastDecodedPixelBuffer = nil
        decodedPixelSeq = 0
        lastEncodedPixelSeq = 0
        lastOnDemandEncodeAt = 0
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

private let carPlayBridgeEncodeOutput: VTCompressionOutputCallback = { refcon, _, status, infoFlags, sampleBuffer in
    guard let refcon else { return }
    let bridge = Unmanaged<ZeehoCarPlayInstrumentBridge>.fromOpaque(refcon).takeUnretainedValue()
    if status != noErr {
        bridge.handleEncoderCallbackError(status)
        return
    }
    if infoFlags.contains(.frameDropped) || sampleBuffer == nil {
        bridge.handleEncoderFrameDropped()
        return
    }
    if let sampleBuffer {
        bridge.handleEncodedCarPlayFrame(sampleBuffer)
    }
}

extension ZeehoCarPlayInstrumentBridge {
    fileprivate func handleEncoderFrameDropped() {
        queue.async { [weak self] in
            guard let self else { return }
            self.inFlightEncodes = max(0, self.inFlightEncodes - 1)
            self.forceNextKeyFrame = true
            self.servicePendingPullOnDemandLocked()
        }
    }

    fileprivate func handleEncoderCallbackError(_ status: OSStatus) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inFlightEncodes = max(0, self.inFlightEncodes - 1)
            if self.configuredRoute == "auto" {
                self.fallbackToPassthrough = true
                self.waitingForIDR = true
                self.onLog?("编码回调异常 (\(status))，已自动切直通路线")
                self.onKeyframeRequested?()
            } else {
                self.forceNextKeyFrame = true
                self.servicePendingPullOnDemandLocked()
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

        /// 严格保持极核仪表 1024×600 点对点原生分辨率（零拉伸、零缩放开销、100% 兼容 iOS CarPlay），
        /// 通过 widthPhysicalMM 物理屏宽精准调控 CarPlay 图标大小与视野舒展度
        var pixelWidth: Int {
            return 1024
        }

        var pixelHeight: Int {
            return 600
        }

        var widthPhysicalMM: Int {
            switch self {
            case .compact: return 150
            case .standard: return 250
            case .spacious: return 300
            }
        }

        var summary: String {
            switch self {
            case .compact:
                return "1024×600 大图标模式（150 mm）：图标与字号最大，适合戴厚手套远距离盲操。"
            case .standard:
                return "1024×600 舒展标准模式（250 mm · 推荐）：点对点零黑边直出仪表，图标间距舒适、地图视野更宽阔。"
            case .spacious:
                return "1024×600 宽阔高密度模式（300 mm）：同屏显示更多地图与卡片细节，视野最开阔。"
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
    private static let depthKey = "zeehocoui.proj.adapted_depth.v2"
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
        adaptedBufferDepth = (4...12).contains(savedDepth) ? savedDepth : 6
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
        if adaptedBufferDepth < 12 {
            adaptedBufferDepth = min(12, adaptedBufferDepth + 1)
        }
        return adaptedBufferDepth
    }

    func recordAdaptiveSessionComplete(hadJumps: Bool) {
        guard adaptiveBufferEnabled else { return }
        learnedSessions += 1
        if !hadJumps && adaptedBufferDepth > 4 {
            adaptedBufferDepth -= 1
        }
    }

    func resetAdaptiveBuffer() {
        adaptedBufferDepth = 6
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
        let depth = (4...12).contains(savedDepth) ? savedDepth : 6
        let adaptive = d.object(forKey: adaptiveKey) == nil ? true : d.bool(forKey: adaptiveKey)
        let hb = d.string(forKey: handlebarModeKey) ?? "carPlay"
        return (bps, fps, route, depth, adaptive, hb)
    }
}

enum ZeehoCastNetHelper {
    /// 被动 TCP 监听参数：绝不加 requiredInterfaceType = .wifi（否则在无外网车机热点/切网瞬间 NWListener 会停留在 .waiting 导致投屏无法启动）
    static func makeListenerTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        return params
    }

    /// 主动探测极核车机 10930 端口专用出站参数：禁用 Nagle 延迟 + 禁止走蜂窝网卡误发到公网
    static func makeVehicleWifiTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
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
