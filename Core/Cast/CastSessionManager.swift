import Foundation
import Network
import NetworkExtension
import SystemConfiguration.CaptiveNetwork
import UIKit

/// 主 App 侧仪表 Wi-Fi 投屏会话管理器
/// 支持两种投屏通道：
/// 1) 主 App 1024×600 直推（高德导航 / AE3 Pro 孪生仪表）—— 免 ReplayKit、免 App Group、单包版直接可用；
/// 2) ReplayKit 屏幕广播镜像 —— 完整包镜像手机全屏。
@MainActor
final class CastSessionManager: ObservableObject {
    static let shared = CastSessionManager()

    enum CastSource: String, CaseIterable, Identifiable {
        case navigation = "高德导航直推"
        case twinDash = "AE3 Pro 孪生仪表"
        case screenMirror = "手机屏幕镜像"

        var id: String { rawValue }

        var subtitle: String {
            switch self {
            case .navigation:
                return "1024×600 仪表横屏直推 · 免点系统录屏 · 单包版直接可用"
            case .twinDash:
                return "全屏实时速度/电量/ANT 20S 保护板直推 · 单包版直接可用"
            case .screenMirror:
                return "ReplayKit 录屏镜像任意 App · 需完整包与 App Group"
            }
        }

        var iconName: String {
            switch self {
            case .navigation: return "arrow.triangle.turn.up.right.diamond.fill"
            case .twinDash: return "gauge.with.dots.needle.67percent"
            case .screenMirror: return "rectangle.inset.filled.and.person.filled"
            }
        }

        var isDirectMode: Bool {
            self != .screenMirror
        }
    }

    enum Preset: String, CaseIterable, Identifiable {
        case standard = "标准 1024×600 · 24fps"
        case high = "高清 1024×600 · 30fps"
        case eco = "省电 800×480 · 15fps"

        var id: String { rawValue }
        var profile: CastVideoProfile {
            switch self {
            case .standard: return CastVideoProfile(width: 1024, height: 600, fps: 24, bitrate: 2_000_000)
            case .high: return CastVideoProfile(width: 1024, height: 600, fps: 30, bitrate: 2_600_000)
            case .eco: return CastVideoProfile(width: 800, height: 480, fps: 15, bitrate: 1_200_000)
            }
        }
    }

    enum DashboardProbeState: Equatable {
        case idle
        case probing
        case ready(String)
        case notListening(String)
        case wrongNetwork(String)

        var text: String {
            switch self {
            case .idle: return "尚未探测车机投屏口（10930）"
            case .probing: return "正在探测仪表 192.168.0.1:10930…"
            case .ready(let m), .notListening(let m), .wrongNetwork(let m): return m
            }
        }

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }
    }

    @Published var ssidInput: String = ""
    @Published var passwordInput: String = "12345678"
    @Published var targetIP: String = "192.168.0.1"
    @Published var selectedSource: CastSource = .navigation {
        didSet {
            UserDefaults.standard.set(selectedSource.rawValue, forKey: sourceStoreKey)
            refreshPreviewFrame()
        }
    }
    @Published var selectedPreset: Preset = .standard {
        didSet { UserDefaults.standard.set(selectedPreset.rawValue, forKey: presetStoreKey) }
    }
    @Published var keepScreenAwake: Bool = true {
        didSet {
            UserDefaults.standard.set(keepScreenAwake, forKey: awakeStoreKey)
            updateIdleTimer()
        }
    }

    @Published private(set) var currentSSID: String = ""
    @Published private(set) var localWiFiIP: String = ""
    @Published private(set) var isRouteReady = false
    @Published private(set) var probeState: DashboardProbeState = .idle
    @Published private(set) var statusText = "请连接车机 Wi-Fi 热点（如 ZEEHO-xxxx）后一键开投"
    @Published private(set) var activeGrant: CastGrant?
    @Published private(set) var heartbeat: CastHeartbeat?
    @Published private(set) var isDirectCasting = false
    @Published private(set) var joiningWiFi = false
    @Published private(set) var previewImage: UIImage?

    private var pathMonitor: Network.NWPathMonitor?
    private var latestPath: Network.NWPath?
    private var heartbeatTimer: Task<Void, Never>?
    private var renderPumpTask: Task<Void, Never>?
    private var probeConn: NWConnection?
    private var directEngine: CastBroadcastEngine?

    private let ssidStoreKey = "zeeholite.cast.lastSSID.v1"
    private let sourceStoreKey = "zeeholite.cast.source.v1"
    private let presetStoreKey = "zeeholite.cast.preset.v1"
    private let awakeStoreKey = "zeeholite.cast.awake.v1"

    private init() {
        ssidInput = UserDefaults.standard.string(forKey: ssidStoreKey) ?? ""
        if let rawSrc = UserDefaults.standard.string(forKey: sourceStoreKey),
           let parsed = CastSource(rawValue: rawSrc) {
            selectedSource = parsed
        }
        if let rawPreset = UserDefaults.standard.string(forKey: presetStoreKey),
           let parsed = Preset(rawValue: rawPreset) {
            selectedPreset = parsed
        }
        keepScreenAwake = UserDefaults.standard.object(forKey: awakeStoreKey) as? Bool ?? true
    }

    var broadcastExtensionBundleID: String {
        (Bundle.main.bundleIdentifier ?? "com.zeeholite.app") + ".broadcast"
    }

    var isCastingLive: Bool {
        if isDirectCasting { return true }
        if let hb = heartbeat, hb.isFresh, hb.isActive { return true }
        return false
    }

    var homeStatusText: String {
        if isCastingLive {
            if let hb = heartbeat, hb.sentFrames > 0 {
                return "投屏中 · \(hb.fps)fps"
            }
            return "投屏连接中"
        }
        if probeState.isReady { return "仪表就绪" }
        return "未投屏"
    }

    func startMonitoring() {
        if pathMonitor == nil {
            let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
            pathMonitor = monitor
            monitor.pathUpdateHandler = { [weak self] path in
                Task { @MainActor in
                    self?.latestPath = path
                    self?.refreshWiFiStatus()
                }
            }
            monitor.start(queue: .main)
        }
        refreshWiFiStatus()
        refreshPreviewFrame()
        startHeartbeatPolling()
    }

    func stopMonitoring() {
        if !isDirectCasting {
            heartbeatTimer?.cancel()
            heartbeatTimer = nil
        }
    }

    func refreshWiFiStatus() {
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            Task { @MainActor in
                guard let self else { return }
                let ssid = network?.ssid ?? Self.captiveSSID() ?? ""
                self.currentSSID = ssid
                if let path = self.latestPath,
                   let route = try? CastRouteChecks.captureRoute(path: path, targetIP: self.targetIP) {
                    self.localWiFiIP = route.sourceIP
                    self.isRouteReady = true
                    if !self.isCastingLive {
                        self.statusText = "Wi-Fi 已就绪（\(route.sourceIP) → \(route.targetIP)）"
                        self.probeDashboard10930()
                    }
                } else {
                    self.localWiFiIP = ""
                    self.isRouteReady = false
                    self.probeState = .wrongNetwork(
                        ssid.isEmpty
                            ? "未检测到车机热点（请先在系统设置连接 ZEEHO-xxxx）"
                            : "当前 Wi-Fi「\(ssid)」不是车机热点网段（需 192.168.0.x）"
                    )
                    if !self.isCastingLive {
                        self.statusText = self.probeState.text
                    }
                }
            }
        }
    }

    /// 主动探测车机 192.168.0.1:10930 投屏报名口（对齐 Z-Link 投屏页在线检测）
    func probeDashboard10930() {
        guard !isCastingLive else { return }
        guard let path = latestPath,
              let wifi = path.availableInterfaces.first(where: { $0.type == .wifi }),
              let route = try? CastRouteChecks.captureRoute(path: path, targetIP: targetIP),
              let ipv4 = IPv4Address(targetIP),
              let params = try? route.parameters(interface: wifi) else {
            probeState = .wrongNetwork("未连接车机 Wi-Fi 热点（\(targetIP) 不可达）")
            return
        }

        probeConn?.cancel()
        probeState = .probing
        let conn = NWConnection(host: .ipv4(ipv4), port: NWEndpoint.Port(rawValue: CastPorts.standardIOS.announcement)!, using: params)
        probeConn = conn

        var settled = false
        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !settled else { return }
                switch state {
                case .ready:
                    settled = true
                    conn.cancel()
                    self.probeConn = nil
                    self.probeState = .ready("车机在线 · 10930 投屏口已就绪")
                    DiagnosticsStore.log("CAST", "10930 探测通过（\(route.sourceIP) → \(self.targetIP)）", level: .ok)
                case .failed(let err):
                    settled = true
                    conn.cancel()
                    self.probeConn = nil
                    self.probeState = .notListening("车机热点已连，但 10930 未响应（请确认仪表已进入投屏页：\(err.localizedDescription)）")
                default:
                    break
                }
            }
        }
        conn.start(queue: .global(qos: .userInitiated))

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !settled else { return }
            settled = true
            conn.cancel()
            self.probeConn = nil
            self.probeState = .notListening("10930 探测超时，请确认 AE3 Pro 仪表已切到投屏页面")
        }
    }

    // MARK: - 主 App 一键直推（免 ReplayKit / 免 App Group / 单包版直接可用）

    func startDirectCast() {
        guard selectedSource.isDirectMode else {
            _ = prepareBroadcastGrant()
            return
        }
        guard let path = latestPath else {
            statusText = "尚未获取 Wi-Fi 路由，请先点「重新检测」"
            return
        }
        do {
            let route = try CastRouteChecks.captureRoute(path: path, targetIP: targetIP)
            let now = Date().timeIntervalSince1970
            let grant = CastGrant(
                id: UUID().uuidString,
                targetIP: targetIP,
                route: route,
                ports: .standardIOS,
                profile: selectedPreset.profile,
                issuedAt: now,
                expiresAt: now + 7200,
                revoked: false,
                reason: ""
            )

            stopDirectCast(silent: true)
            probeConn?.cancel()
            probeConn = nil

            let engine = CastBroadcastEngine()
            directEngine = engine
            activeGrant = grant
            isDirectCasting = true
            statusText = "正在向 AE3 Pro 仪表（\(targetIP)）发起直推握手…"
            updateIdleTimer()

            DiagnosticsStore.log("CAST", "启动主 App 直推：源=\(selectedSource.rawValue) 档位=\(selectedPreset.rawValue) 路由=\(route.sourceIP)→\(targetIP)", level: .ok)

            if selectedSource == .navigation {
                AmapNavigationManager.shared.startLocationUpdates()
            }

            engine.startDirect(
                grant: grant,
                onHeartbeat: { [weak self] hb in
                    Task { @MainActor in
                        guard let self else { return }
                        self.heartbeat = hb
                        if hb.isActive {
                            self.statusText = "\(hb.phase)：\(hb.detail)"
                        }
                    }
                },
                onError: { [weak self] errMsg in
                    Task { @MainActor in
                        guard let self else { return }
                        self.stopDirectCast(silent: true)
                        self.statusText = "直推中断：\(errMsg)"
                        DiagnosticsStore.log("CAST", "直推中断：\(errMsg)", level: .error)
                    }
                }
            )

            startRenderPump(engine: engine, profile: grant.profile)
        } catch {
            statusText = "启动直推失败：\(error.localizedDescription)"
            DiagnosticsStore.log("CAST", statusText, level: .error)
        }
    }

    func stopDirectCast(silent: Bool = false) {
        renderPumpTask?.cancel()
        renderPumpTask = nil
        directEngine?.stop()
        directEngine = nil
        isDirectCasting = false
        activeGrant = nil
        updateIdleTimer()
        if !silent {
            statusText = "已停止仪表投屏"
            DiagnosticsStore.log("CAST", "用户手动停止直推投屏")
        }
    }

    private func startRenderPump(engine: CastBroadcastEngine, profile: CastVideoProfile) {
        renderPumpTask?.cancel()
        // 主 App 渲染节拍控制在 10~15fps（导航与仪表信息足够丝滑且手机不发热，仪表 0x72 拉帧时自动补帧）
        let renderFps = min(15, max(8, profile.fps / 2))
        let intervalNs = UInt64(1_000_000_000 / renderFps)
        renderPumpTask = Task { [weak self] in
            var tickCount = 0
            while !Task.isCancelled {
                guard let self, self.isDirectCasting else { break }
                let snap = DashRenderSnapshot.capture(source: self.selectedSource)
                let image = DashFrameRenderer.render(snapshot: snap, width: profile.width, height: profile.height)
                if let cg = image.cgImage {
                    engine.handleRenderedImage(cg)
                }
                if tickCount % 5 == 0 {
                    self.previewImage = image
                }
                tickCount += 1
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    func refreshPreviewFrame() {
        guard selectedSource.isDirectMode else { return }
        let snap = DashRenderSnapshot.capture(source: selectedSource)
        previewImage = DashFrameRenderer.render(snapshot: snap, width: selectedPreset.profile.width, height: selectedPreset.profile.height)
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isDirectCasting && keepScreenAwake
    }

    // MARK: - 模式 3：ReplayKit 手机屏幕镜像（完整包）

    func joinVehicleWiFi() {
        let ssid = ssidInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else {
            statusText = "请先填写车机热点名称（如 ZEEHO-xxxx）"
            return
        }
        UserDefaults.standard.set(ssid, forKey: ssidStoreKey)
        joiningWiFi = true
        statusText = "正在请求系统连接热点「\(ssid)」…"
        DiagnosticsStore.log("CAST", "请求加入车机热点：\(ssid)")

        let cfg = passwordInput.isEmpty
            ? NEHotspotConfiguration(ssid: ssid)
            : NEHotspotConfiguration(ssid: ssid, passphrase: passwordInput, isWEP: false)
        cfg.joinOnce = false

        NEHotspotConfigurationManager.shared.apply(cfg) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.joiningWiFi = false
                if let err = error as NSError?,
                   !(err.domain == NEHotspotConfigurationErrorDomain && err.code == NEHotspotConfigurationError.alreadyAssociated.rawValue) {
                    self.statusText = "当前签名证书未含自动切 Wi-Fi 权限，请前往「系统设置 → 无线局域网」手动连接热点「\(ssid)」"
                    DiagnosticsStore.log("CAST", self.statusText, level: .warn)
                } else {
                    self.statusText = "热点配置已应用，正在检测仪表路由…"
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self.refreshWiFiStatus()
                }
            }
        }
    }

    func prepareBroadcastGrant() -> Bool {
        guard let path = latestPath else {
            statusText = "尚未获取到 Wi-Fi 路由状态，请先点「重新检测」"
            return false
        }
        do {
            let route = try CastRouteChecks.captureRoute(path: path, targetIP: targetIP)
            let mailbox = try CastMailbox()
            let now = Date().timeIntervalSince1970
            let grant = CastGrant(
                id: UUID().uuidString,
                targetIP: targetIP,
                route: route,
                ports: .standardIOS,
                profile: selectedPreset.profile,
                issuedAt: now,
                expiresAt: now + 3600,
                revoked: false,
                reason: ""
            )
            try mailbox.writeGrant(grant)
            activeGrant = grant
            statusText = "镜像票据已就绪（\(route.sourceIP) → \(targetIP)），请点下方系统屏幕直播按钮选「ZeehoLite 投屏」"
            DiagnosticsStore.log("CAST", "已签发 ReplayKit 镜像票据 id=\(grant.id.prefix(8))", level: .ok)
            return true
        } catch {
            statusText = "准备屏幕镜像失败：\(error.localizedDescription)"
            DiagnosticsStore.log("CAST", statusText, level: .error)
            return false
        }
    }

    func stopBroadcast() {
        stopDirectCast(silent: true)
        if let grant = activeGrant, let mailbox = try? CastMailbox() {
            mailbox.revokeGrant(id: grant.id, reason: "user_stopped")
        }
        activeGrant = nil
        statusText = "已停止仪表投屏"
        DiagnosticsStore.log("CAST", "用户手动停止投屏")
    }

    private func startHeartbeatPolling() {
        heartbeatTimer?.cancel()
        heartbeatTimer = Task { [weak self] in
            while !Task.isCancelled {
                if let self, !self.isDirectCasting, let mailbox = try? CastMailbox(), let hb = mailbox.readHeartbeat() {
                    self.heartbeat = hb
                    if hb.isFresh && hb.isActive {
                        self.statusText = "\(hb.phase)：\(hb.detail)"
                    }
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
        }
    }

    private static func captiveSSID() -> String? {
        guard let interfaces = CNCopySupportedInterfaces() as? [String] else { return nil }
        for iface in interfaces {
            if let info = CNCopyCurrentNetworkInfo(iface as CFString) as? [String: Any],
               let ssid = info[kCNNetworkInfoKeySSID as String] as? String,
               !ssid.isEmpty {
                return ssid
            }
        }
        return nil
    }
}
