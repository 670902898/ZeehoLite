import Foundation
import Network
import NetworkExtension
import SystemConfiguration.CaptiveNetwork

/// 主 App 侧仪表 Wi-Fi 投屏会话管理器
/// 负责：引导加入车机 Wi-Fi 热点、检测 192.168.0.1 路由、签发跨进程 CastGrant、轮询 Broadcast 心跳状态
@MainActor
final class CastSessionManager: ObservableObject {
    static let shared = CastSessionManager()

    @Published var ssidInput: String = ""
    @Published var passwordInput: String = "12345678"
    @Published var targetIP: String = "192.168.0.1"
    @Published var selectedPreset: Preset = .standard

    @Published private(set) var currentSSID: String = ""
    @Published private(set) var localWiFiIP: String = ""
    @Published private(set) var isRouteReady = false
    @Published private(set) var statusText = "请连接车机 Wi-Fi 热点（如 ZEEHO-xxxx）后准备投屏"
    @Published private(set) var activeGrant: CastGrant?
    @Published private(set) var heartbeat: CastHeartbeat?
    @Published private(set) var joiningWiFi = false

    enum Preset: String, CaseIterable, Identifiable {
        case standard = "标准 1024×600 · 30fps"
        case smooth = "省电 1024×600 · 24fps"
        case compat = "兼容 800×480 · 20fps"

        var id: String { rawValue }
        var profile: CastVideoProfile {
            switch self {
            case .standard: return .standard
            case .smooth: return .smooth
            case .compat: return .compat
            }
        }
    }

    private var pathMonitor: Network.NWPathMonitor?
    private var latestPath: Network.NWPath?
    private var heartbeatTimer: Task<Void, Never>?

    private let ssidStoreKey = "zeeholite.cast.lastSSID.v1"

    private init() {
        ssidInput = UserDefaults.standard.string(forKey: ssidStoreKey) ?? ""
    }

    var broadcastExtensionBundleID: String {
        (Bundle.main.bundleIdentifier ?? "com.zeeholite.app") + ".broadcast"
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
        startHeartbeatPolling()
    }

    func stopMonitoring() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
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
                    if self.activeGrant == nil {
                        self.statusText = "Wi-Fi 已就绪（本机 \(route.sourceIP) → 仪表 \(route.targetIP)）"
                    }
                } else {
                    self.localWiFiIP = ""
                    self.isRouteReady = false
                    if self.activeGrant == nil {
                        self.statusText = ssid.isEmpty
                            ? "未检测到车机 Wi-Fi 网段（需同网段访问 \(self.targetIP)）"
                            : "当前 Wi-Fi「\(ssid)」不在 \(self.targetIP) 子网内，请切换到车机热点"
                    }
                }
            }
        }
    }

    /// 引导系统加入车机 Wi-Fi 热点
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
                    self.statusText = "当前签名证书未含自动切 Wi-Fi 权限，请前往「系统设置 → 无线局域网」手动连接车机热点「\(ssid)」，切回本应用即可自动识别仪表路由"
                    DiagnosticsStore.log("CAST", self.statusText, level: .warn)
                } else {
                    self.statusText = "热点配置已应用，正在检测仪表路由…"
                    DiagnosticsStore.log("CAST", "热点「\(ssid)」加入指令完成", level: .ok)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self.refreshWiFiStatus()
                }
            }
        }
    }

    /// 为系统屏幕直播扩展签发短期投屏票据（用户随后点击 ReplayKit 按钮开始推流）
    func prepareBroadcastGrant() -> Bool {
        guard let path = latestPath else {
            statusText = "尚未获取到 Wi-Fi 路由状态，请先刷新"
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
            statusText = "投屏票据已就绪（\(route.sourceIP) → \(targetIP)），请点击下方「开始屏幕投屏」并确认直播"
            DiagnosticsStore.log("CAST", "已签发投屏票据 id=\(grant.id.prefix(8)) profile=\(selectedPreset.rawValue)", level: .ok)
            return true
        } catch {
            statusText = "准备投屏失败：\(error.localizedDescription)"
            DiagnosticsStore.log("CAST", statusText, level: .error)
            return false
        }
    }

    func stopBroadcast() {
        if let grant = activeGrant, let mailbox = try? CastMailbox() {
            mailbox.revokeGrant(id: grant.id, reason: "user_stopped")
        }
        activeGrant = nil
        statusText = "已通知停止仪表投屏"
        DiagnosticsStore.log("CAST", "用户手动停止投屏")
    }

    private func startHeartbeatPolling() {
        heartbeatTimer?.cancel()
        heartbeatTimer = Task { [weak self] in
            while !Task.isCancelled {
                if let self, let mailbox = try? CastMailbox(), let hb = mailbox.readHeartbeat() {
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
