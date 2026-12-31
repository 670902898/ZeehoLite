import CoreGraphics
import CoreLocation
import CoreMedia
import CoreVideo
import Foundation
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
        picker.tintColor = .label
        pickerView = picker
        super.init()
        pickerView.showsMicrophoneButton = false
        pickerView.preferredExtension = resolvedTargetBundleIdentifier
        publishObservedState()
    }

    /// The sender bundle id is supplied by the host build configuration or Info.plist.
    /// An absent id means this app was built without the dedicated sender target.
    @objc public var resolvedTargetBundleIdentifier: String? {
        let value = targetOverride ?? Bundle.main.object(forInfoDictionaryKey: extensionIdentifierKey) as? String
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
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


/// A visible host control that relays a user tap to RPSystemBroadcastPickerView's
/// system-owned button. The picker itself stays in the hierarchy but is covered.
private final class ScreenCastPickerControl: UIControl {
    private let picker: RPSystemBroadcastPickerView
    private let stack = UIStackView()
    private let icon = UIImageView(image: UIImage(systemName: "record.circle"))
    private let label = UILabel()

    init(picker: RPSystemBroadcastPickerView) {
        self.picker = picker
        super.init(frame: .zero)
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityTraits = .button

        picker.alpha = 0.01
        picker.isUserInteractionEnabled = false
        addSubview(picker)

        icon.tintColor = .label
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),
        ])
        label.textColor = .label
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 1
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let title = chinese ? "开始投屏" : "Start Broadcast"
        label.text = title
        accessibilityLabel = title

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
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
        addTarget(self, action: #selector(activate), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        picker.frame = bounds
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.72 : 1 }
    }

    @objc private func activate() {
        if let control = Self.systemControl(in: picker) {
            control.sendActions(for: .touchUpInside)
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

    private let queue = DispatchQueue(label: "io.github.lswlc33.zeehocoui.navcast", qos: .userInitiated)
    private let stateLock = NSLock()
    private let phoneUUID = UUID().uuidString

    // 导航参数状态（在 queue 内读写；中国大陆 Apple MapKit 底图与叠加层统一使用 GCJ-02 坐标）
    private var maxWidth = 1600
    private var maxHeight = 770
    private var canvasWidth = 1600
    private var canvasHeight = 770
    private var dark = true
    private var cruise = false
    private var overview = false
    private var renderStyle = "auto" // "auto" = 亮屏实景地图+锁屏自动切纯CPU矢量图; "vector" = 全天候 Z-Link 纯黑 OLED 矢量模式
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

    // 地图快照与渲染缓存
    private var activeSnapshotter: MKMapSnapshotter?
    private var lastSnapshot: MKMapSnapshotter.Snapshot?
    private var lastSnapshotOrigin: CLLocationCoordinate2D?
    private var lastSnapshotHeading: Double = 0
    private var lastSnapshotAt: CFAbsoluteTime = 0
    private var lastComposedImage: UIImage?
    private var lastPixelBuffer: CVPixelBuffer?
    private var pixelPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var framePumpTimer: DispatchSourceTimer?
    private var lastClockText = ""
    private var frameDirty = true
    private var lastEncoderRebuildAt: CFAbsoluteTime = 0

    // CastWire TCP 服务端与 H.264 编码器
    private var listeners: [NWListener] = []
    private var connections: [NWConnection] = []
    private var keepaliveTimers: [DispatchSourceTimer] = []
    private var config: CastWire.CaptureConfig?
    private var encoder: VTCompressionSession?
    private var rsaPrivateKey: SecKey?
    private var rsaPublicKeySPKI: Data?
    private var pendingDataConnection: NWConnection?
    private var pendingDataPulls = 0
    private var latestFrame: Data?
    private var sentFirstFrame = false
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
        var ok = false
        queue.sync {
            self.stopLocked()
            self.applyStartArgsLocked(obj)
            guard self.originGcj != nil else {
                self.appendLog("缺少定位起点，无法启动离屏导航")
                ok = false
                return
            }
            self.ensureSessionKeyPair()
            self.startListenersLocked()
            self.stateLock.lock()
            self._running = true
            self.stateLock.unlock()
            self.appendLog("离屏地图推流已启动 (\(self.canvasWidth)x\(self.canvasHeight) · \(self.renderStyle == "vector" ? "OLED 矢量" : "智能双模"))")
            self.drawAndPushFrameLocked(forceKeyFrame: true)
            if !self.isAppInBackground && self.renderStyle != "vector" {
                self.requestMapSnapshotLocked(force: true)
            }
            self.startFramePumpLocked()
            ok = true
        }
        if ok {
            DispatchQueue.main.async { [weak self] in
                self?.startMainThreadServices()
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
                self.activeSnapshotter?.cancel()
                self.activeSnapshotter = nil
            }
            self.drawAndPushFrameLocked(forceKeyFrame: false)
        }
    }

    func stop() -> Bool {
        DispatchQueue.main.async { [weak self] in
            self?.stopMainThreadServices()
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
                self.activeSnapshotter?.cancel()
                self.activeSnapshotter = nil
                self.appendLog("\(reason)：自动切换纯 CPU 锁屏矢量渲染持续推流")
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
        maxWidth = max(320, min(3840, (obj["width"] as? NSNumber)?.intValue ?? 1600))
        maxHeight = max(240, min(2160, (obj["height"] as? NSNumber)?.intValue ?? 770))
        canvasWidth = (maxWidth / 2) * 2
        canvasHeight = (maxHeight / 2) * 2
        dark = (obj["dark"] as? Bool) ?? ((obj["dark"] as? String) != "false")
        cruise = (obj["cruise"] as? Bool) ?? ((obj["cruise"] as? String) == "true")
        overview = (obj["overview"] as? Bool) ?? false
        renderStyle = Self.nonEmptyString(obj["renderStyle"]) ?? "auto"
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

    // MARK: - MKMapSnapshotter 离屏地图渲染（仅前台启用）+ 纯 CPU Z-Link OLED 矢量渲染（锁屏无缝接管）

    private func requestMapSnapshotLocked(force: Bool) {
        guard !isAppInBackground, renderStyle != "vector" else { return }
        guard let origin = originGcj else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if !force && now - lastSnapshotAt < 1.2 { return }
        lastSnapshotAt = now
        activeSnapshotter?.cancel()

        let w = CGFloat(canvasWidth)
        let h = CGFloat(canvasHeight)
        let heading = overview ? 0.0 : desiredBearingLocked()
        currentHeading = heading
        lastSnapshotOrigin = origin
        lastSnapshotHeading = heading

        let options = MKMapSnapshotter.Options()
        options.size = CGSize(width: w, height: h)
        options.scale = 1.0
        options.mapType = .standard
        options.showsBuildings = true
        options.traitCollection = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)

        if overview && routeGcj.count >= 2 {
            var minLat = origin.latitude
            var maxLat = origin.latitude
            var minLon = origin.longitude
            var maxLon = origin.longitude
            for p in routeGcj {
                minLat = min(minLat, p.latitude)
                maxLat = max(maxLat, p.latitude)
                minLon = min(minLon, p.longitude)
                maxLon = max(maxLon, p.longitude)
            }
            if let d = destinationGcj {
                minLat = min(minLat, d.latitude)
                maxLat = max(maxLat, d.latitude)
                minLon = min(minLon, d.longitude)
                maxLon = max(maxLon, d.longitude)
            }
            let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2.0, longitude: (minLon + maxLon) / 2.0)
            let span = MKCoordinateSpan(
                latitudeDelta: max(0.005, (maxLat - minLat) * 1.55),
                longitudeDelta: max(0.005, (maxLon - minLon) * 1.55)
            )
            options.region = MKCoordinateRegion(center: center, span: span)
        } else {
            options.camera = MKMapCamera(
                lookingAtCenter: origin,
                fromDistance: cruise ? 480 : 380,
                pitch: 45,
                heading: heading
            )
        }

        let snapshotter = MKMapSnapshotter(options: options)
        activeSnapshotter = snapshotter
        snapshotter.start(with: queue) { [weak self] snapshot, error in
            guard let self, self.activeSnapshotter === snapshotter else { return }
            self.activeSnapshotter = nil
            if let snapshot {
                self.lastSnapshot = snapshot
                self.frameDirty = true
                self.drawAndPushFrameLocked(forceKeyFrame: false)
            } else if let error {
                self.appendLog("实景地图暂不可用，自动使用纯 CPU 矢量图: \(error.localizedDescription)")
                self.frameDirty = true
                self.drawAndPushFrameLocked(forceKeyFrame: false)
            }
        }
    }

    private func drawAndPushFrameLocked(forceKeyFrame: Bool) {
        let size = CGSize(width: canvasWidth, height: canvasHeight)
        guard size.width >= 64, size.height >= 64 else { return }

        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        let clockStr = df.string(from: Date())
        lastClockText = clockStr
        frameDirty = false

        let inBackground = isAppInBackground
        let snapshot = lastSnapshot
        let origin = originGcj
        let destination = destinationGcj
        let route = routeGcj
        let heading = overview ? 0.0 : desiredBearingLocked()
        currentHeading = heading

        let snapshotStale: Bool = {
            if snapshot == nil { return true }
            if overview { return false }
            guard let prev = lastSnapshotOrigin, let cur = origin else { return true }
            let moved = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                .distance(from: CLLocation(latitude: cur.latitude, longitude: cur.longitude))
            return moved > 55.0
        }()

        // 锁屏/后台、用户选择纯黑 OLED 矢量模式、或实景快照不可用/滞后时，无缝使用 100% 纯 CPU CoreGraphics 矢量渲染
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

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let image = renderer.image { ctx in
            let cg = ctx.cgContext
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
            } else if let snapshot {
                drawMapKitSnapshotFrame(
                    cg: cg,
                    size: size,
                    snapshot: snapshot,
                    clockStr: clockStr,
                    speedText: speedText,
                    origin: origin,
                    destination: destination,
                    route: route,
                    heading: heading
                )
            }
        }

        lastComposedImage = image
        stateLock.lock()
        _latestPreviewImage = image
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?._previewView?.image = image
        }

        if let cgImage = image.cgImage, let buffer = makePixelBufferLocked(from: cgImage, width: config?.width ?? canvasWidth, height: config?.height ?? canvasHeight) {
            lastPixelBuffer = buffer
            encodePixelBufferLocked(buffer, forceKeyFrame: forceKeyFrame || latestFrame == nil)
        }
    }

    // MARK: - 渲染模式 A：Z-Link 纯黑 OLED 双栏矢量仪表（100% 纯 CPU CoreGraphics，锁屏永不断更）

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
        let rect = CGRect(origin: .zero, size: size)
        UIColor.black.setFill()
        cg.fill(rect)

        // 统一以 1024×600 逻辑坐标系按画幅等比自适应（兼容 1600×770 / 1280×720 / 1024×600 / 800×480）
        let logicalW: CGFloat = 1024
        let logicalH: CGFloat = max(480, min(640, logicalW * (size.height / max(1, size.width))))
        cg.saveGState()
        cg.scaleBy(x: size.width / logicalW, y: size.height / logicalH)

        let cardBg = UIColor(red: 16/255, green: 20/255, blue: 28/255, alpha: 1)
        let cardStroke = UIColor(red: 56/255, green: 189/255, blue: 248/255, alpha: 0.30)
        let cyan = UIColor(red: 56/255, green: 189/255, blue: 248/255, alpha: 1)
        let blue = UIColor(red: 59/255, green: 130/255, blue: 246/255, alpha: 1)
        let green = UIColor(red: 34/255, green: 197/255, blue: 94/255, alpha: 1)
        let amber = UIColor(red: 245/255, green: 158/255, blue: 11/255, alpha: 1)

        let pad: CGFloat = 20
        let leftW: CGFloat = 398
        let cardH = logicalH - pad * 2
        let leftRect = CGRect(x: pad, y: pad, width: leftW, height: cardH)
        Self.fillRoundedRect(cg: cg, rect: leftRect, radius: 24, fill: cardBg, stroke: cardStroke, lineWidth: 1.5)

        // 顶部状态栏：车型名 + 锁屏矢量标记 + 时间
        Self.drawText(vehicleName, in: CGRect(x: leftRect.minX + 22, y: leftRect.minY + 18, width: 170, height: 28), font: .systemFont(ofSize: 21, weight: .bold), color: .white)
        let modeBadge = inBackground ? "锁屏保活" : "OLED 矢量"
        let badgeRect = CGRect(x: leftRect.minX + 196, y: leftRect.minY + 18, width: 92, height: 26)
        Self.fillRoundedRect(cg: cg, rect: badgeRect, radius: 13, fill: (inBackground ? green : cyan).withAlphaComponent(0.18), stroke: (inBackground ? green : cyan).withAlphaComponent(0.55), lineWidth: 1)
        Self.drawText(modeBadge, in: CGRect(x: badgeRect.minX, y: badgeRect.minY + 4, width: badgeRect.width, height: 18), font: .systemFont(ofSize: 13, weight: .bold), color: inBackground ? green : cyan, alignment: .center)
        Self.drawText(clockStr, in: CGRect(x: leftRect.maxX - 96, y: leftRect.minY + 18, width: 76, height: 28), font: .monospacedDigitSystemFont(ofSize: 21, weight: .semibold), color: UIColor(white: 0.78, alpha: 1), alignment: .right)

        let footerHeight: CGFloat = 92
        let contentTop = leftRect.minY + 60
        let contentBottom = leftRect.maxY - footerHeight - 10
        let contentH = max(140, contentBottom - contentTop)

        let hasRouteNav = !cruise && (destination != nil || route.count >= 2)
        if hasRouteNav {
            // 转向大图标（优先 SF Symbol，保持与 Z-Link 一致）
            let iconRect = CGRect(x: leftRect.minX + 22, y: contentTop + 8, width: 96, height: 96)
            let symCfg = UIImage.SymbolConfiguration(pointSize: 68, weight: .bold)
            if let sym = UIImage(systemName: turnSymbol, withConfiguration: symCfg)?.withTintColor(cyan, renderingMode: .alwaysOriginal) {
                let sz = sym.size
                sym.draw(in: CGRect(x: iconRect.midX - sz.width * 0.5, y: iconRect.midY - sz.height * 0.5, width: sz.width, height: sz.height))
            } else {
                Self.drawManeuverArrow(in: cg, rect: iconRect, action: guidanceAction, color: cyan)
            }

            // 距下一路口距离 + 当前/下一道路名
            let distStr = guidanceDistance.isEmpty ? "前方" : guidanceDistance
            Self.drawText(distStr, in: CGRect(x: leftRect.minX + 132, y: contentTop + 12, width: leftRect.width - 152, height: 56), font: .monospacedDigitSystemFont(ofSize: 44, weight: .bold), color: .white)
            let roadLabel = roadName.isEmpty ? "前方路口" : roadName
            Self.drawText(roadLabel, in: CGRect(x: leftRect.minX + 132, y: contentTop + 70, width: leftRect.width - 152, height: 28), font: .systemFont(ofSize: 19, weight: .semibold), color: cyan)

            // 中文转向提示（最多 2 行）
            let hintY = contentTop + min(114, contentH * 0.42)
            Self.drawText(guidanceTitle, in: CGRect(x: leftRect.minX + 22, y: hintY, width: leftRect.width - 44, height: 74), font: .systemFont(ofSize: 24, weight: .semibold), color: .white, lines: 2)

            // 剩余里程/ETA + 终点名
            let remainLabel = !remainingText.isEmpty ? remainingText : (!tripDetail.isEmpty ? tripDetail : "正在导航中")
            Self.drawText(remainLabel, in: CGRect(x: leftRect.minX + 22, y: contentBottom - 62, width: leftRect.width - 44, height: 28), font: .monospacedDigitSystemFont(ofSize: 21, weight: .semibold), color: green)
            Self.drawText("终点：\(tripTitle)", in: CGRect(x: leftRect.minX + 22, y: contentBottom - 30, width: leftRect.width - 44, height: 24), font: .systemFont(ofSize: 16, weight: .regular), color: UIColor(white: 0.65, alpha: 1))
        } else {
            // 自由巡航态：超大实时车速 + 车机连线提示
            let bigY = contentTop + max(10, (contentH - 190) * 0.35)
            Self.drawText(speedText, in: CGRect(x: leftRect.minX + 20, y: bigY, width: leftRect.width - 40, height: 112), font: .monospacedDigitSystemFont(ofSize: 100, weight: .bold), color: .white, alignment: .center)
            Self.drawText(speedUnit, in: CGRect(x: leftRect.minX + 20, y: bigY + 108, width: leftRect.width - 40, height: 26), font: .systemFont(ofSize: 21, weight: .semibold), color: cyan, alignment: .center)
            let stateHint = isVehicleConnected ? "极核仪表巡航推流已连接" : "等待极核车机 Wi-Fi 接入"
            Self.drawText(stateHint, in: CGRect(x: leftRect.minX + 20, y: bigY + 144, width: leftRect.width - 40, height: 26), font: .systemFont(ofSize: 18, weight: .semibold), color: isVehicleConnected ? green : amber, alignment: .center)
        }

        // 左卡底部 3 联车况条：车速 / 电量 / 软件续航
        let dividerY = leftRect.maxY - footerHeight
        cg.setStrokeColor(UIColor(white: 1, alpha: 0.12).cgColor)
        cg.setLineWidth(1)
        cg.move(to: CGPoint(x: leftRect.minX + 22, y: dividerY))
        cg.addLine(to: CGPoint(x: leftRect.maxX - 22, y: dividerY))
        cg.strokePath()

        let colW = (leftRect.width - 36) / 3.0
        let colY = dividerY + 14
        let socInt = Int(socText.filter { $0.isNumber }) ?? 80
        let socColor = socInt <= 20 ? UIColor.systemRed : (socInt <= 45 ? amber : green)
        Self.drawMetricColumn(title: "车速", value: speedText, unit: "km/h", x: leftRect.minX + 18, y: colY, width: colW, valueColor: .white)
        Self.drawMetricColumn(title: "电量", value: socText, unit: "", x: leftRect.minX + 18 + colW, y: colY, width: colW, valueColor: socColor)
        Self.drawMetricColumn(title: "预估续航", value: rangeText, unit: "", x: leftRect.minX + 18 + colW * 2, y: colY, width: colW, valueColor: blue)

        // 右侧矢量导航地图面板
        let mapX = leftRect.maxX + 18
        let mapRect = CGRect(x: mapX, y: pad, width: logicalW - mapX - pad, height: cardH)
        Self.fillRoundedRect(cg: cg, rect: mapRect, radius: 24, fill: UIColor(red: 10/255, green: 14/255, blue: 22/255, alpha: 1), stroke: UIColor(white: 1, alpha: 0.10), lineWidth: 1)

        cg.saveGState()
        UIBezierPath(roundedRect: mapRect, cornerRadius: 24).addClip()
        Self.drawMapGrid(cg: cg, rect: mapRect)

        if !cruise && route.count >= 2 {
            if overview || origin == nil {
                Self.drawOverviewVectorRoute(cg: cg, rect: mapRect, route: route, rider: origin, cyan: cyan, green: green, amber: amber, blue: blue)
            } else if let rider = origin {
                Self.drawHeadingUpVectorRoute(
                    cg: cg,
                    rect: mapRect,
                    route: route,
                    rider: rider,
                    destination: destination ?? route.last,
                    headingDeg: heading,
                    speedKph: speedVal,
                    cyan: cyan,
                    green: green,
                    amber: amber,
                    blue: blue
                )
            }
        } else {
            Self.drawCruiseVectorRadar(
                cg: cg,
                rect: mapRect,
                headingDeg: heading,
                vehicleName: vehicleName,
                voltageText: voltageText,
                powerText: powerText,
                cyan: cyan,
                blue: blue
            )
        }

        // 右上角罗盘 / 朝向胶囊
        let compassRect = CGRect(x: mapRect.maxX - 134, y: mapRect.minY + 14, width: 118, height: 30)
        Self.fillRoundedRect(cg: cg, rect: compassRect, radius: 15, fill: UIColor.black.withAlphaComponent(0.62), stroke: UIColor(white: 1, alpha: 0.16), lineWidth: 1)
        let headingLabel = overview ? "路线全览" : (headingMode == "North" ? "正北朝上" : "车头朝上")
        Self.drawText("N · \(headingLabel)", in: CGRect(x: compassRect.minX + 6, y: compassRect.minY + 6, width: compassRect.width - 12, height: 18), font: .systemFont(ofSize: 13, weight: .semibold), color: UIColor(white: 0.88, alpha: 1), alignment: .center)

        cg.restoreGState()
        cg.restoreGState()
    }

    // MARK: - 渲染模式 B：前台 Apple MapKit 实景地图 + Z-Link 增强 HUD 叠加

    private func drawMapKitSnapshotFrame(
        cg: CGContext,
        size: CGSize,
        snapshot: MKMapSnapshotter.Snapshot,
        clockStr: String,
        speedText: String,
        origin: CLLocationCoordinate2D?,
        destination: CLLocationCoordinate2D?,
        route: [CLLocationCoordinate2D],
        heading: Double
    ) {
        let rect = CGRect(origin: .zero, size: size)
        let isDark = dark
        snapshot.image.draw(in: rect)

        // 路线与起终点标记
        if !cruise && route.count >= 2 {
            let path = UIBezierPath()
            for (idx, pt) in route.enumerated() {
                let p = snapshot.point(for: pt)
                if idx == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            UIColor(red: 0.0, green: 0.22, blue: 0.48, alpha: 0.88).setStroke()
            path.lineWidth = max(10, min(size.width, size.height) * 0.022)
            path.stroke()
            UIColor(red: 0.14, green: 0.76, blue: 1.0, alpha: 1.0).setStroke()
            path.lineWidth = max(6, min(size.width, size.height) * 0.013)
            path.stroke()
        }
        if !cruise, let dest = destination {
            let dp = snapshot.point(for: dest)
            let r = max(8, min(size.width, size.height) * 0.018)
            UIColor.white.setFill()
            cg.fillEllipse(in: CGRect(x: dp.x - r - 3, y: dp.y - r - 3, width: (r + 3) * 2, height: (r + 3) * 2))
            UIColor(red: 1.0, green: 0.34, blue: 0.20, alpha: 1).setFill()
            cg.fillEllipse(in: CGRect(x: dp.x - r, y: dp.y - r, width: r * 2, height: r * 2))
        }
        if let orig = origin {
            let op = snapshot.point(for: orig)
            let r = max(12, min(size.width, size.height) * 0.024)
            let relAngle: CGFloat = overview ? CGFloat(heading * .pi / 180.0) : 0
            Self.drawRiderChevron(cg: cg, at: op, radius: r, rotationRad: relAngle)
        }

        // HUD 叠加层
        let landscape = size.width >= size.height
        let scale = min(size.width / (landscape ? 760.0 : 560.0), size.height / 480.0)
        let inset = 16.0 * scale
        let corner = 24.0 * scale
        let cardW = size.width * (landscape ? 0.42 : 0.66)
        let guidanceH = 178.0 * scale
        let tripH = 122.0 * scale
        let speedD = 124.0 * scale

        let panelBg = isDark ? UIColor(red: 0.04, green: 0.09, blue: 0.15, alpha: 0.90) : UIColor(white: 1.0, alpha: 0.94)
        let panelBorder = isDark ? UIColor(white: 1.0, alpha: 0.14) : UIColor(white: 0.0, alpha: 0.08)
        let fgColor = isDark ? UIColor.white : UIColor(red: 0.04, green: 0.08, blue: 0.13, alpha: 1.0)
        let mutedColor = isDark ? UIColor(red: 0.71, green: 0.78, blue: 0.87, alpha: 1.0) : UIColor(red: 0.28, green: 0.34, blue: 0.42, alpha: 1.0)
        let accentColor = isDark ? UIColor(red: 0.35, green: 0.89, blue: 0.99, alpha: 1.0) : UIColor(red: 0.0, green: 0.42, blue: 0.71, alpha: 1.0)

        // 左上：转向引导卡
        let guidanceRect = CGRect(x: inset, y: inset, width: cardW, height: guidanceH)
        Self.fillRoundedRect(cg: cg, rect: guidanceRect, radius: corner, fill: panelBg, stroke: panelBorder, lineWidth: max(1, 1.2 * scale))

        let iconBox = CGRect(x: guidanceRect.minX + 18 * scale, y: guidanceRect.midY - 36 * scale, width: 72 * scale, height: 72 * scale)
        let symCfg = UIImage.SymbolConfiguration(pointSize: max(24, 52 * scale), weight: .bold)
        if let sym = UIImage(systemName: turnSymbol, withConfiguration: symCfg)?.withTintColor(accentColor, renderingMode: .alwaysOriginal) {
            let sz = sym.size
            sym.draw(in: CGRect(x: iconBox.midX - sz.width * 0.5, y: iconBox.midY - sz.height * 0.5, width: sz.width, height: sz.height))
        } else {
            Self.drawManeuverArrow(in: cg, rect: iconBox, action: guidanceAction, color: accentColor)
        }

        let textX = iconBox.maxX + 14 * scale
        let textW = guidanceRect.maxX - textX - 16 * scale
        let distStr = guidanceDistance.isEmpty ? (cruise ? "自由巡航" : "前方") : guidanceDistance
        Self.drawText(distStr, in: CGRect(x: textX, y: guidanceRect.minY + 18 * scale, width: textW, height: 46 * scale), font: .monospacedDigitSystemFont(ofSize: max(18, 36 * scale), weight: .bold), color: fgColor)
        if !roadName.isEmpty {
            Self.drawText(roadName, in: CGRect(x: textX, y: guidanceRect.minY + 64 * scale, width: textW, height: 24 * scale), font: .systemFont(ofSize: max(12, 18 * scale), weight: .semibold), color: accentColor)
        }
        Self.drawText(guidanceTitle, in: CGRect(x: textX, y: guidanceRect.minY + (roadName.isEmpty ? 76 : 92) * scale, width: textW, height: 70 * scale), font: .systemFont(ofSize: max(14, 22 * scale), weight: .semibold), color: mutedColor, lines: 2)

        // 左下：行程摘要 + 电量续航 + 时钟
        let tripRect = CGRect(x: inset, y: size.height - inset - tripH, width: cardW, height: tripH)
        Self.fillRoundedRect(cg: cg, rect: tripRect, radius: corner, fill: panelBg, stroke: panelBorder, lineWidth: max(1, 1.2 * scale))

        let topLine = !remainingText.isEmpty ? remainingText : tripTitle
        Self.drawText(topLine, in: CGRect(x: tripRect.minX + 20 * scale, y: tripRect.minY + 16 * scale, width: tripRect.width - 104 * scale, height: 38 * scale), font: .systemFont(ofSize: max(16, 28 * scale), weight: .bold), color: fgColor)
        Self.drawText(clockStr, in: CGRect(x: tripRect.maxX - 88 * scale, y: tripRect.minY + 18 * scale, width: 68 * scale, height: 32 * scale), font: .monospacedDigitSystemFont(ofSize: max(13, 21 * scale), weight: .semibold), color: mutedColor, alignment: .right)

        let vehicleLine = "\(vehicleName) · 电量 \(socText) · 续航 \(rangeText)"
        let subText = tripDetail.isEmpty ? vehicleLine : "\(tripDetail) · \(socText) · \(rangeText)"
        Self.drawText(subText, in: CGRect(x: tripRect.minX + 20 * scale, y: tripRect.minY + 62 * scale, width: tripRect.width - 40 * scale, height: 36 * scale), font: .systemFont(ofSize: max(12, 19 * scale), weight: .medium), color: mutedColor)

        // 右上：实时车速圆环
        let speedRect = CGRect(x: size.width - inset - speedD, y: inset, width: speedD, height: speedD)
        let sPath = UIBezierPath(ovalIn: speedRect)
        panelBg.setFill(); sPath.fill()
        panelBorder.setStroke(); sPath.lineWidth = max(1, 1.4 * scale); sPath.stroke()

        Self.drawText(speedText, in: CGRect(x: speedRect.minX + 6, y: speedRect.minY + speedD * 0.20, width: speedD - 12, height: speedD * 0.44), font: .monospacedDigitSystemFont(ofSize: max(18, 38 * scale), weight: .bold), color: fgColor, alignment: .center)
        Self.drawText(speedUnit, in: CGRect(x: speedRect.minX + 6, y: speedRect.minY + speedD * 0.64, width: speedD - 12, height: speedD * 0.24), font: .systemFont(ofSize: max(10, 16 * scale), weight: .medium), color: mutedColor, alignment: .center)
    }

    // MARK: - 纯 CPU 矢量路线与车头朝上旋转绘制

    private static func drawMapGrid(cg: CGContext, rect: CGRect) {
        cg.setStrokeColor(UIColor(white: 1, alpha: 0.045).cgColor)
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
    }

    private static func drawHeadingUpVectorRoute(
        cg: CGContext,
        rect: CGRect,
        route: [CLLocationCoordinate2D],
        rider: CLLocationCoordinate2D,
        destination: CLLocationCoordinate2D?,
        headingDeg: Double,
        speedKph: Double,
        cyan: UIColor,
        green: UIColor,
        amber: UIColor,
        blue: UIColor
    ) {
        let cosLat = max(0.2, cos(rider.latitude * .pi / 180.0))
        let theta = headingDeg * .pi / 180.0
        let sinT = sin(theta)
        let cosT = cos(theta)

        // 按车速动态调整视野半径（低速 280m 看清近路口，高速 520m 提前看清远弯道）
        let aheadMeters = max(280.0, min(560.0, 280.0 + speedKph * 4.5))
        let pixelsPerMeter = (rect.height * 0.62) / CGFloat(aheadMeters)
        let anchor = CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.68)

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

        // 查找离骑手最近的轨迹点索引，将已走路段与待走路段分层渲染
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

        // 1) 已驶过路段（暗灰蓝）
        if closestIdx > 0 {
            let passed = UIBezierPath()
            passed.move(to: projected[0])
            for i in 1...closestIdx { passed.addLine(to: projected[i]) }
            passed.lineCapStyle = .round
            passed.lineJoinStyle = .round
            passed.lineWidth = 7
            UIColor(red: 100/255, green: 116/255, blue: 139/255, alpha: 0.45).setStroke()
            passed.stroke()
        }

        // 2) 待行驶路线（外层青色辉光 + 核心高亮路径）
        if closestIdx < projected.count - 1 {
            let upcoming = UIBezierPath()
            upcoming.move(to: projected[closestIdx])
            for i in (closestIdx + 1)..<projected.count { upcoming.addLine(to: projected[i]) }
            upcoming.lineCapStyle = .round
            upcoming.lineJoinStyle = .round

            upcoming.lineWidth = 22
            cyan.withAlphaComponent(0.24).setStroke()
            upcoming.stroke()

            upcoming.lineWidth = 8.5
            cyan.setStroke()
            upcoming.stroke()
        }

        // 3) 起终点标记（落入视野内时绘制）
        if let firstPt = projected.first, rect.insetBy(dx: -20, dy: -20).contains(firstPt) {
            drawDot(cg: cg, at: firstPt, radius: 7.5, color: green)
        }
        if let dest = destination {
            let dp = project(dest)
            if rect.insetBy(dx: -20, dy: -20).contains(dp) {
                drawDot(cg: cg, at: dp, radius: 13, color: UIColor.white)
                drawDot(cg: cg, at: dp, radius: 9.5, color: amber)
            }
        }

        // 4) 骑手方向箭头（固定朝上）
        drawDot(cg: cg, at: anchor, radius: 28, color: blue.withAlphaComponent(0.22))
        drawRiderChevron(cg: cg, at: anchor, radius: 16, rotationRad: 0)

        // 5) 左下角比例尺
        let scaleMeters: Double = aheadMeters >= 450 ? 200 : 100
        let barW = CGFloat(scaleMeters) * pixelsPerMeter
        let barX = rect.minX + 18
        let barY = rect.maxY - 22
        cg.setStrokeColor(UIColor(white: 0.78, alpha: 0.75).cgColor)
        cg.setLineWidth(2)
        cg.move(to: CGPoint(x: barX, y: barY - 6))
        cg.addLine(to: CGPoint(x: barX, y: barY))
        cg.addLine(to: CGPoint(x: barX + barW, y: barY))
        cg.addLine(to: CGPoint(x: barX + barW, y: barY - 6))
        cg.strokePath()
        drawText("\(Int(scaleMeters)) m", in: CGRect(x: barX, y: barY - 24, width: max(60, barW), height: 18), font: .monospacedDigitSystemFont(ofSize: 13, weight: .semibold), color: UIColor(white: 0.80, alpha: 1), alignment: .center)
    }

    private static func drawOverviewVectorRoute(
        cg: CGContext,
        rect: CGRect,
        route: [CLLocationCoordinate2D],
        rider: CLLocationCoordinate2D?,
        cyan: UIColor,
        green: UIColor,
        amber: UIColor,
        blue: UIColor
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
        let availW = rect.width - pad * 2
        let availH = rect.height - pad * 2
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
        let path = UIBezierPath()
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.addLine(to: p) }
        path.lineCapStyle = .round
        path.lineJoinStyle = .round

        path.lineWidth = 18
        cyan.withAlphaComponent(0.25).setStroke()
        path.stroke()

        path.lineWidth = 6.5
        cyan.setStroke()
        path.stroke()

        drawDot(cg: cg, at: pts[0], radius: 8, color: green)
        drawDot(cg: cg, at: pts[pts.count - 1], radius: 9.5, color: amber)

        if let rider {
            let rp = mapPoint(rider)
            if rect.insetBy(dx: 8, dy: 8).contains(rp) {
                drawDot(cg: cg, at: rp, radius: 16, color: blue.withAlphaComponent(0.32))
                drawDot(cg: cg, at: rp, radius: 8.5, color: .white)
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
        cyan: UIColor,
        blue: UIColor
    ) {
        let center = CGPoint(x: rect.midX, y: rect.midY - 8)
        for r in [66.0, 124.0, 182.0] {
            let circle = UIBezierPath(arcCenter: center, radius: CGFloat(r), startAngle: 0, endAngle: .pi * 2, clockwise: true)
            circle.lineWidth = 1.5
            cyan.withAlphaComponent(0.20).setStroke()
            circle.stroke()
        }
        // 正北方向指针点（随车头旋转）
        let theta = headingDeg * .pi / 180.0
        let northX = center.x - CGFloat(sin(theta)) * 182
        let northY = center.y - CGFloat(cos(theta)) * 182
        drawDot(cg: cg, at: CGPoint(x: northX, y: northY), radius: 11, color: UIColor.systemRed.withAlphaComponent(0.88))
        drawText("N", in: CGRect(x: northX - 9, y: northY - 9, width: 18, height: 18), font: .systemFont(ofSize: 12, weight: .bold), color: .white, alignment: .center)

        drawDot(cg: cg, at: center, radius: 24, color: blue.withAlphaComponent(0.26))
        drawRiderChevron(cg: cg, at: center, radius: 15, rotationRad: 0)

        let infoParts = [vehicleName, voltageText.isEmpty ? nil : voltageText, powerText.isEmpty ? nil : powerText].compactMap { $0 }
        let footer = infoParts.isEmpty ? "极核实时巡航 · 锁屏后台持续更新" : infoParts.joined(separator: " · ")
        drawText(footer, in: CGRect(x: rect.minX + 16, y: rect.maxY - 44, width: rect.width - 32, height: 26), font: .monospacedDigitSystemFont(ofSize: 18, weight: .semibold), color: UIColor(white: 0.74, alpha: 1), alignment: .center)
    }

    private static func drawRiderChevron(cg: CGContext, at pt: CGPoint, radius: CGFloat, rotationRad: CGFloat) {
        cg.saveGState()
        cg.translateBy(x: pt.x, y: pt.y)
        cg.rotate(by: rotationRad)
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 0, y: -radius))
        path.addLine(to: CGPoint(x: radius * 0.76, y: radius * 0.85))
        path.addLine(to: CGPoint(x: 0, y: radius * 0.42))
        path.addLine(to: CGPoint(x: -radius * 0.76, y: radius * 0.85))
        path.close()
        UIColor(red: 0.08, green: 0.62, blue: 1.0, alpha: 1.0).setFill()
        path.fill()
        UIColor.white.setStroke()
        path.lineWidth = max(2.2, radius * 0.16)
        path.lineJoinStyle = .round
        path.stroke()
        cg.restoreGState()
    }

    private static func fillRoundedRect(cg: CGContext, rect: CGRect, radius: CGFloat, fill: UIColor, stroke: UIColor? = nil, lineWidth: CGFloat = 1) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        fill.setFill()
        path.fill()
        if let stroke {
            stroke.setStroke()
            path.lineWidth = lineWidth
            path.stroke()
        }
    }

    private static func drawDot(cg: CGContext, at pt: CGPoint, radius: CGFloat, color: UIColor) {
        color.setFill()
        cg.fillEllipse(in: CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2))
    }

    private static func drawMetricColumn(title: String, value: String, unit: String, x: CGFloat, y: CGFloat, width: CGFloat, valueColor: UIColor) {
        let combined = unit.isEmpty ? value : "\(value) \(unit)"
        drawText(combined, in: CGRect(x: x, y: y, width: width, height: 32), font: .monospacedDigitSystemFont(ofSize: 22, weight: .bold), color: valueColor, alignment: .center)
        drawText(title, in: CGRect(x: x, y: y + 34, width: width, height: 20), font: .systemFont(ofSize: 14, weight: .regular), color: UIColor(white: 0.58, alpha: 1), alignment: .center)
    }

    private static func drawText(
        _ text: String,
        in rect: CGRect,
        font: UIFont,
        color: UIColor,
        alignment: NSTextAlignment = .left,
        lines: Int = 1
    ) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        if lines > 1 {
            (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs, context: nil)
        } else {
            (text as NSString).draw(in: rect, withAttributes: attrs)
        }
    }

    private static func drawManeuverArrow(in cg: CGContext, rect: CGRect, action: String, color: UIColor) {
        cg.saveGState()
        color.setStroke()
        color.setFill()
        cg.setLineWidth(max(4, rect.width * 0.12))
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        let cx = rect.midX
        let cy = rect.midY
        let r = min(rect.width, rect.height) * 0.36
        let upper = action.uppercased()
        if upper.contains("LEFT") {
            cg.move(to: CGPoint(x: cx + r * 0.2, y: cy + r))
            cg.addLine(to: CGPoint(x: cx + r * 0.2, y: cy - r * 0.1))
            cg.addLine(to: CGPoint(x: cx - r, y: cy - r * 0.1))
            cg.strokePath()
            cg.move(to: CGPoint(x: cx - r * 0.5, y: cy - r * 0.6))
            cg.addLine(to: CGPoint(x: cx - r, y: cy - r * 0.1))
            cg.addLine(to: CGPoint(x: cx - r * 0.5, y: cy + r * 0.4))
            cg.strokePath()
        } else if upper.contains("RIGHT") {
            cg.move(to: CGPoint(x: cx - r * 0.2, y: cy + r))
            cg.addLine(to: CGPoint(x: cx - r * 0.2, y: cy - r * 0.1))
            cg.addLine(to: CGPoint(x: cx + r, y: cy - r * 0.1))
            cg.strokePath()
            cg.move(to: CGPoint(x: cx + r * 0.5, y: cy - r * 0.6))
            cg.addLine(to: CGPoint(x: cx + r, y: cy - r * 0.1))
            cg.addLine(to: CGPoint(x: cx + r * 0.5, y: cy + r * 0.4))
            cg.strokePath()
        } else if upper.contains("TURN") || upper.contains("UTURN") {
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
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            let df = DateFormatter()
            df.dateFormat = "HH:mm"
            let nowClock = df.string(from: Date())
            if self.frameDirty || nowClock != self.lastClockText || self.lastPixelBuffer == nil {
                self.drawAndPushFrameLocked(forceKeyFrame: self.latestFrame == nil)
            } else if let buf = self.lastPixelBuffer, self.mediaStarted {
                self.encodePixelBufferLocked(buf, forceKeyFrame: self.latestFrame == nil)
            }
        }
        timer.resume()
        framePumpTimer = timer
    }

    // MARK: - CVPixelBuffer & VideoToolbox H.264 编码（支持锁屏/解锁后会话失效自动重建）

    private func makePixelBufferLocked(from cgImage: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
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
        CVPixelBufferLockBaseAddress(dest, [])
        defer { CVPixelBufferUnlockBaseAddress(dest, []) }
        guard let base = CVPixelBufferGetBaseAddress(dest) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(dest),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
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
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: config.fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: config.bitrate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1))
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
        let pts = CMTime(seconds: CFAbsoluteTimeGetCurrent(), preferredTimescale: 90_000)
        let props: CFDictionary? = forceKeyFrame ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary) : nil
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
            var output = Data()
            let bytes = UnsafeRawBufferPointer(start: pointer, count: total)
            var offset = 0
            while offset + 4 <= total {
                let b0 = UInt32(bytes[offset])
                let b1 = UInt32(bytes[offset + 1])
                let b2 = UInt32(bytes[offset + 2])
                let b3 = UInt32(bytes[offset + 3])
                let length = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
                offset += 4
                guard offset + length <= total else { return }
                output.append(contentsOf: [0, 0, 0, 1])
                output.append(contentsOf: bytes[offset..<(offset + length)])
                offset += length
            }
            guard !output.isEmpty else { return }
            if let desc = CMSampleBufferGetFormatDescription(sample), CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_H264 {
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
                    output = self.parameterSetsData(desc) + output
                }
            }
            if self.latestFrame == nil { self.appendLog("导航首帧 H.264 编码完成 (\(output.count) B)") }
            self.latestFrame = output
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

    // MARK: - CastWire 10920/10921/10922 TCP 协议栈

    private func startListenersLocked() {
        let endpoints = [(CastWire.portControl, "control"), (CastWire.portMedia, "media"), (CastWire.portData, "data")]
        for (port, name) in endpoints {
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)),
                  let listener = try? NWListener(using: .tcp, on: nwPort) else {
                appendLog("TCP 端口 \(port) 监听失败")
                continue
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.acceptLocked(conn, channel: name)
            }
            listener.start(queue: queue)
            listeners.append(listener)
        }
    }

    private func acceptLocked(_ connection: NWConnection, channel: String) {
        connections.append(connection)
        stateLock.lock(); _vehicleConnected = true; stateLock.unlock()
        appendLog("车机已接入 \(channel) 通道")
        connection.start(queue: queue)
        receiveLocked(connection, channel: channel, buffer: Data())
    }

    private func detachConnectionLocked(_ connection: NWConnection, channel: String) {
        connection.cancel()
        connections.removeAll { $0 === connection }
        if pendingDataConnection === connection {
            pendingDataConnection = nil
            pendingDataPulls = 0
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
            if let chunk { bytes.append(chunk) }
            if error != nil {
                self.detachConnectionLocked(connection, channel: channel)
                return
            }
            do {
                let consumed = try self.consumeLocked(bytes, connection: connection, channel: channel)
                bytes.removeFirst(consumed)
                if complete {
                    self.detachConnectionLocked(connection, channel: channel)
                    return
                }
                self.receiveLocked(connection, channel: channel, buffer: bytes)
            } catch {
                self.appendLog("车机协议帧异常 (\(channel))")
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
                    try sendLocked(CastWire.ControlFrame(type: CastWire.msgMirrorControl, body: Data("{\"control\":1}".utf8)), on: connection)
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
            default: break
            }
            return count
        }
        guard bytes.count >= CastWire.mediaHeader else { return 0 }
        let bodyLength = Int(bytes.navReadU16LE(at: 2))
        let count = CastWire.mediaHeader + bodyLength
        guard bytes.count >= count else { return 0 }
        guard let request = try CastWire.decodeMediaFrame(bytes) else { return count }
        if channel == "media" {
            try handleMediaLocked(request, connection: connection)
            return count
        }
        if request.command == CastWire.cmdPullFrame {
            pendingDataConnection = connection
            pendingDataPulls += 1
            flushPendingDataPullLocked()
        }
        return count
    }

    private func handleMediaLocked(_ request: CastWire.MediaFrame, connection: NWConnection) throws {
        switch request.command {
        case CastWire.cmdConfigure:
            let next = try CastWire.CaptureConfig.parse(request.body)
            guard next.encoder == Int32(CastWire.codecAVC), next.fps > 0, next.bitrate > 0 else { return }
            config = next
            latestFrame = nil
            sentFirstFrame = false
            mediaStarted = false
            frameIndex = 0
            // 按车机协商分辨率自适应画幅（例如 AE3 Pro 1600x770）
            canvasWidth = (next.width / 2) * 2
            canvasHeight = (next.height / 2) * 2
            createEncoderLocked(config: next)
            appendLog("车机协商画幅 \(next.width)x\(next.height) @ \(next.fps)fps")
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
            appendLog("车机开始拉取导航视频流")
            try sendLocked(CastWire.MediaFrame(command: CastWire.cmdStartAck, serial: request.serial).encoded(), on: connection)
            if let buf = lastPixelBuffer {
                encodePixelBufferLocked(buf, forceKeyFrame: true)
            } else {
                drawAndPushFrameLocked(forceKeyFrame: true)
            }
            flushPendingDataPullLocked()
        default: break
        }
    }

    private func flushPendingDataPullLocked() {
        guard mediaStarted, pendingDataPulls > 0, let frame = latestFrame, let connection = pendingDataConnection else { return }
        pendingDataPulls -= 1
        var payload = CastWire.encodeFramePacket(frame, index: frameIndex, extended: config?.extended == true)
        if config?.extended == true { frameIndex &+= 1 }
        if !sentFirstFrame {
            if config?.extended != true {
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

    private func startKeepaliveLocked(on connection: NWConnection) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection else { return }
            try? self.sendLocked(CastWire.ControlFrame(type: CastWire.msgPing), on: connection)
        }
        timer.resume()
        keepaliveTimers.append(timer)
    }

    private func sendLocked(_ frame: CastWire.ControlFrame, on connection: NWConnection) throws { try sendLocked(frame.encoded(), on: connection) }
    private func sendLocked(_ data: Data, on connection: NWConnection) throws { connection.send(content: data, completion: .contentProcessed { _ in }) }

    private func ensureSessionKeyPair() {
        guard rsaPrivateKey == nil else { return }
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 1024,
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
        let blockSize = SecKeyGetBlockSize(priv)
        guard payload.count <= blockSize - 11 else { return nil }
        var padded = Data([0x00, 0x01])
        padded.append(Data(repeating: 0xff, count: blockSize - 3 - payload.count))
        padded.append(0x00)
        padded.append(payload)
        var error: Unmanaged<CFError>?
        return SecKeyCreateSignature(priv, .rsaSignatureRaw, padded as CFData, &error) as Data?
    }

    private func phoneInfoReplyLocked(for body: Data) -> Data? {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let huid = obj["HUID"] as? String, !huid.isEmpty,
              let pubSpki = rsaPublicKeySPKI,
              let signed = signHuid(huid) else { return nil }
        let reply: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": phoneUUID,
            "phoneBrand": "Apple",
            "phoneModel": "iPhone",
            "phoneOsVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "phoneOs": "Android",
            "package": "io.github.lswlc33.zeehocoui",
            "versionCode": Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 91,
            "token": 0,
            "pubkey": pubSpki.base64EncodedString(),
            "encryptedHUID": signed.base64EncodedString(),
            "bluetoothName": "",
            "supportH264IFrame": true,
            "supportFunctionEx": 1073741952,
        ]
        return try? JSONSerialization.data(withJSONObject: reply)
    }

    private func stopLocked() {
        framePumpTimer?.cancel()
        framePumpTimer = nil
        activeSnapshotter?.cancel()
        activeSnapshotter = nil
        keepaliveTimers.forEach { $0.cancel() }
        keepaliveTimers.removeAll()
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        connections.forEach { $0.cancel() }
        connections.removeAll()
        if let encoder {
            VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(encoder)
            self.encoder = nil
        }
        pixelPool = nil
        poolWidth = 0
        poolHeight = 0
        config = nil
        lastSnapshot = nil
        lastSnapshotOrigin = nil
        lastComposedImage = nil
        lastPixelBuffer = nil
        pendingDataConnection = nil
        pendingDataPulls = 0
        latestFrame = nil
        sentFirstFrame = false
        mediaStarted = false
        frameIndex = 0
        stateLock.lock()
        _running = false
        _vehicleConnected = false
        _latestPreviewImage = nil
        stateLock.unlock()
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
        Int32(bitPattern: UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24)
    }
    func navReadU16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }
}
