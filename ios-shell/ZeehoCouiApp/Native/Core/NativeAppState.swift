import BackgroundTasks
import Combine
import CoreLocation
import Foundation
import SwiftUI
import UIKit
import UserNotifications
import ZeehoSystemShared

/// 应用外观主题模式（跟随系统 / 浅色模式 / 深色模式；蓝牙孪生仪表独立固定深色 HUD，不受此项影响）
enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色模式"
        case .dark: return "深色模式"
        }
    }

    var shortTitle: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var uiInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// 对齐小组件外观约定：-1 = 跟随系统，0 = 浅色，1 = 深色
    var widgetDarkModeCode: Int {
        switch self {
        case .system: return -1
        case .light: return 0
        case .dark: return 1
        }
    }
}

/// 车辆 3D/2D 外观与车漆涂装偏好（支持官方 3D、zeeho-3d-models 在线预设库、本地 .glb/图片与实时车漆改色）
struct VehicleArtworkPreference: Codable, Equatable {
    enum DisplayMode: String, Codable, CaseIterable, Identifiable {
        case model3D = "3d"
        case image2D = "2d"

        var id: String { rawValue }
        var title: String { self == .model3D ? "3D 交互车模" : "2D 高清立绘" }
    }

    enum PaintFinish: String, Codable, CaseIterable, Identifiable {
        case original = "original"
        case gloss = "gloss"
        case metallic = "metallic"
        case matte = "matte"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .original: return "原厂车漆"
            case .gloss: return "高光亮面"
            case .metallic: return "金属珠光"
            case .matte: return "哑光磨砂"
            }
        }
    }

    var mode: DisplayMode = .model3D
    var custom3dUrlOrPreset: String = ""     // 为空时自动使用云端 vehiclePic3dUrl 或 AE3 Pro 官方 GLB
    var localGlbFilename: String = ""        // 用户导入到缓存目录的本地 .glb 文件名
    var localImageFilename: String = ""      // 用户导入的自定义 2D 图片文件名
    var paintHex: String = ""                // 如 "#FF6B00"；为空保持原厂材质色
    var paintFinish: PaintFinish = .original
}

/// 桌面小组件、单实例灵动岛实时活动与后台定位保活偏好
struct SystemSurfacePreferences: Codable, Equatable {
    var enabled: Bool = true
    var liveVehicleActivity: Bool = true
    var liveChargingActivity: Bool = true
    var independentRefreshEnabled: Bool = true
    var keepAliveMode: String = "off"        // 默认关闭后台定位保活，用户手动开启后生效
    var showVehicleName: Bool = true
    var showUpdateTime: Bool = true
    /// 灵动岛未充电时低电量红字提醒阈值（默认 20%，自动与车机「低电量告警阈值」同步，也可单独调整）
    var lowSocThreshold: Int = 20
    /// 是否将极核云端车辆消息与关键车况事件推送到 iPhone 系统通知中心（同步镜像至 Apple Watch）
    var notificationsEnabled: Bool = false
    var notifyCloudMessages: Bool = true
    var notifyChargeComplete: Bool = true
    var notifyLowBattery: Bool = true
    var notifySecurityEvents: Bool = true

    init() {}

    private enum CodingKeys: String, CodingKey {
        case enabled, liveVehicleActivity, liveChargingActivity, independentRefreshEnabled
        case keepAliveMode, showVehicleName, showUpdateTime, lowSocThreshold
        case notificationsEnabled, notifyCloudMessages, notifyChargeComplete, notifyLowBattery, notifySecurityEvents
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        liveVehicleActivity = (try? c.decode(Bool.self, forKey: .liveVehicleActivity)) ?? true
        liveChargingActivity = (try? c.decode(Bool.self, forKey: .liveChargingActivity)) ?? true
        independentRefreshEnabled = (try? c.decode(Bool.self, forKey: .independentRefreshEnabled)) ?? true
        keepAliveMode = (try? c.decode(String.self, forKey: .keepAliveMode)) ?? "off"
        showVehicleName = (try? c.decode(Bool.self, forKey: .showVehicleName)) ?? true
        showUpdateTime = (try? c.decode(Bool.self, forKey: .showUpdateTime)) ?? true
        lowSocThreshold = (try? c.decode(Int.self, forKey: .lowSocThreshold)) ?? 20
        notificationsEnabled = (try? c.decode(Bool.self, forKey: .notificationsEnabled)) ?? false
        notifyCloudMessages = (try? c.decode(Bool.self, forKey: .notifyCloudMessages)) ?? true
        notifyChargeComplete = (try? c.decode(Bool.self, forKey: .notifyChargeComplete)) ?? true
        notifyLowBattery = (try? c.decode(Bool.self, forKey: .notifyLowBattery)) ?? true
        notifySecurityEvents = (try? c.decode(Bool.self, forKey: .notifySecurityEvents)) ?? true
    }
}

/// 全局应用状态协调中心（单一事实来源：多账号、车库、30s 自动刷新、BMS 自动覆盖电池参数、小组件与单实例灵动岛同步）
@MainActor
final class NativeAppState: ObservableObject {
    static let shared = NativeAppState()

    // 账号与车库
    @Published var accountSnapshot: NativeAccountSnapshot
    @Published var vehicles: [Vehicle] = []
    @Published var selectedVehicle: Vehicle?
    @Published var batteryStatus: BatteryStatus?
    @Published var tireStatus: TireStatus?

    // 骑行、能力表与设置
    @Published var rideSummary = RideSummaryStats()
    @Published var monthRides: [RideTrack] = []
    @Published var selectedRideMonth: Date = Date()
    @Published private(set) var rideDaysByMonth: [String: [RideDayRecord]] = [:]
    @Published private(set) var yearRideDays: [RideDayRecord] = []
    @Published private(set) var isLoadingYearRides = false
    @Published var vehicleSettingsMap: [String: Any] = [:]
    @Published var vehicleCapabilities = VehicleCapabilities()
    @Published var chargePowerOptions: [ChargePowerOptionItem] = ChargePowerOptionItem.defaultOptions
    @Published var drivingModes: [DrivingModeItem] = []
    @Published var vehicleServiceStatus = VehicleServiceStatus()
    @Published var pointsDashboard = PointsDashboard()
    @Published var messages: [MessageItem] = []

    // 派生计算缓存（避免每次 SwiftUI View.body 重绘都遍历 31 天台账，根治页面滑动/跳转掉帧）
    @Published private(set) var cachedRangeEstimate = ZLinkRangeEstimateResult(
        fullKm: nil, remainingKm: nil, learningProgressPct: 0, segmentCount: 0,
        totalLearnedSocDrop: 0, standbyRatePctPerDay: 0, whPerKm: nil, kmPerTenPercent: nil,
        drivenKmSinceCharge: nil, usedSocSinceCharge: nil, lowReserve: false, isColdStartBlended: true
    )
    @Published private(set) var cachedDisplayRangeKm: Double = 0
    @Published private(set) var cachedChargeCalibration = ZLinkChargeCalibrationResult()
    @Published private(set) var cachedChargeEta: ZLinkChargeEtaResult?
    @Published private(set) var cachedLedgerCount: Int = 0
    @Published private(set) var cachedMonthlyLedger = BatteryLedgerSummary()
    private var yearRideLoadedVin: String = ""

    // 外观、胎径与系统能力
    @Published var appearanceMode: AppAppearanceMode = {
        if let raw = UserDefaults.standard.string(forKey: "zeehocoui.native.appearance_mode.v1"),
           let mode = AppAppearanceMode(rawValue: raw) {
            return mode
        }
        return .system
    }() {
        didSet {
            guard oldValue != appearanceMode else { return }
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: "zeehocoui.native.appearance_mode.v1")
            // 推迟至下一帧以柔和溶解过渡切换外观，避免与按钮高亮动画抢帧；小组件/灵动岛同步异步防抖，杜绝点击掉帧
            DispatchQueue.main.async { [weak self] in
                self?.applyAppearanceModeToWindows(animated: true)
            }
            scheduleAppearanceWidgetSync()
        }
    }
    private var appearanceWidgetSyncTask: Task<Void, Never>?

    @Published var rearTireSpec: RearTireSpecOption = {
        let raw = UserDefaults.standard.string(forKey: "zeehocoui.native.rear_tire.v1") ?? RearTireSpecOption.stock90_90_10.rawValue
        return RearTireSpecOption(rawValue: raw) ?? .stock90_90_10
    }() {
        didSet {
            UserDefaults.standard.set(rearTireSpec.rawValue, forKey: "zeehocoui.native.rear_tire.v1")
            recomputeDerivedMetrics()
        }
    }

    @Published var surfacePrefs: SystemSurfacePreferences = {
        if let data = UserDefaults.standard.data(forKey: "zeehocoui.native.surface_prefs.v1"),
           let decoded = try? JSONDecoder().decode(SystemSurfacePreferences.self, from: data) {
            return decoded
        }
        return SystemSurfacePreferences()
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(surfacePrefs) {
                UserDefaults.standard.set(data, forKey: "zeehocoui.native.surface_prefs.v1")
            }
            synchronizeWidgetsAndLiveActivity()
        }
    }

    @Published var artworkByVin: [String: VehicleArtworkPreference] = [:]
    @Published var homeWallpaperFilename: String = UserDefaults.standard.string(forKey: "zeehocoui.native.home_wallpaper.v1") ?? ""

    // 交互反馈与弹窗确认
    @Published var isBootstrapped = false
    @Published var isRefreshing = false
    @Published var isControlling = false
    @Published var toastMessage: String?
    @Published var errorBanner: String?
    @Published var pendingWidgetCommand: String?
    /// 远程「开座垫」指令送达后的 3D 车模座垫展开即时保持窗口（按 VIN 记录，确保 4G 状态未回传前 3D 座垫立即呈现 55° 展开动作）
    @Published private(set) var remoteSeatOpenHoldUntilByVin: [String: Date] = [:]
    private var seatHoldClearTasks: [String: Task<Void, Never>] = [:]

    /// Tab 导航状态
    @Published var activeTabIndex: Int = 0
    @Published var isFullscreenOverlayPresented: Bool = false

    private var autoRefreshTask: Task<Void, Never>?
    private var mailboxPollTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private let artworkKeyPrefix = "zeehocoui.native.artwork.v1."
    private var lastBmsMetricsAt: Date = .distantPast
    private var lastBmsWidgetSyncAt: Date = .distantPast
    private var lastBmsSocDouble: Double = -1
    private var lastBmsCharging: Bool?

    var activeAccount: NativeAccount? {
        accountSnapshot.accounts.first(where: { $0.id == accountSnapshot.activeAccountId })
            ?? accountSnapshot.accounts.first
    }

    var isLoggedIn: Bool {
        guard let acc = activeAccount else { return false }
        return !acc.token.isEmpty
    }

    private init() {
        self.accountSnapshot = NativeAccountSnapshot()
    }

    /// 首帧挂载完成后异步安全恢复 Keychain 账号、导入旧版快照并拉取车况（杜绝 init 期间跨单例重入与阻塞）
    func bootstrapIfNeeded() async {
        applyAppearanceModeToWindows()
        guard !isBootstrapped else { return }
        if let crashText = UserDefaults.standard.string(forKey: "zeehocoui.last_crash_report.v1"), !crashText.isEmpty {
            DiagnosticsStore.log("CRASH", "上次异常堆栈：\n\(crashText)", level: .error)
            UserDefaults.standard.removeObject(forKey: "zeehocoui.last_crash_report.v1")
        }

        let (loaded, migratedPoints) = NativeAccountStore.shared.loadOrMigrate()
        self.accountSnapshot = loaded
        ZeehoCloudClient.shared.gatewayConfig = loaded.gatewayConfig

        if !migratedPoints.isEmpty {
            BatteryAndRangeStore.shared.importMigratedPoints(migratedPoints)
        }

        ExternalBmsManager.shared.onValidProfileReceived = { [weak self] bmsReading in
            guard let self, let vehicle = self.selectedVehicle else { return }
            BatteryAndRangeStore.shared.autoOverwriteFromLiveBmsIfNeeded(
                vin: vehicle.vinNo,
                cellCount: bmsReading.cellCount,
                totalCapacityAh: bmsReading.capacityAh,
                chemistryName: bmsReading.chemistryName,
                liveVoltageV: bmsReading.voltageV
            )

            // 严格节流 BMS 高频帧（每 2.2s 一包），防止持续触发全 App SwiftUI 树重绘、磁盘写与 WidgetKit IPC 造成界面掉帧！
            let now = Date()
            let prevSocDouble = self.lastBmsSocDouble
            let socChanged = abs(bmsReading.socDouble - prevSocDouble) >= 0.1
            let chgChanged = self.lastBmsCharging != bmsReading.isCharging
            let metricsDue = now.timeIntervalSince(self.lastBmsMetricsAt) >= 12.0
            if socChanged || chgChanged || metricsDue {
                self.lastBmsMetricsAt = now
                self.lastBmsSocDouble = bmsReading.socDouble
                self.lastBmsCharging = bmsReading.isCharging
                BatteryAndRangeStore.shared.recordObservation(vehicle: vehicle, battery: self.batteryStatus, liveBms: bmsReading)
                self.recomputeDerivedMetrics()
            }

            let intSocChanged = Int(bmsReading.socDouble.rounded()) != Int(prevSocDouble.rounded())
            if chgChanged || intSocChanged || now.timeIntervalSince(self.lastBmsWidgetSyncAt) >= 18.0 {
                self.lastBmsWidgetSyncAt = now
                self.synchronizeWidgetsAndLiveActivity()
            }
        }

        cancellables.removeAll()
        NotificationCenter.default.publisher(for: Notification.Name("ZeehoCouiWidgetConfirmationAvailable"))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.consumeSystemSurfaceMailbox()
            }
            .store(in: &cancellables)

        isBootstrapped = true
        if isLoggedIn {
            startForegroundLoops()
            await refreshAll(silent: false)
            consumeSystemSurfaceMailbox()
        }
    }

    /// 将外观模式同步至 UIKit Window 层（唯一真源），统一驱动原生 TabBar、导航栏、SwiftUI 视图、Alert 与系统弹窗平滑过渡
    func applyAppearanceModeToWindows(animated: Bool = false) {
        let style = appearanceMode.uiInterfaceStyle
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                guard window.overrideUserInterfaceStyle != style else { continue }
                if animated {
                    UIView.transition(
                        with: window,
                        duration: 0.18,
                        options: [.transitionCrossDissolve, .allowUserInteraction]
                    ) {
                        window.overrideUserInterfaceStyle = style
                    }
                } else {
                    window.overrideUserInterfaceStyle = style
                }
            }
        }
    }

    private func scheduleAppearanceWidgetSync() {
        appearanceWidgetSyncTask?.cancel()
        appearanceWidgetSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            self?.synchronizeWidgetsAndLiveActivity()
        }
    }

    static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    // MARK: - 实时融合续航 / 电量 / 充电时间计算属性

    /// 当前选中车辆的实时电量（连接蓝牙 BMS 时优先采用 BMS 真实 SOC）
    var displaySocPercent: Int {
        if ExternalBmsManager.shared.isConnected, let bms = ExternalBmsManager.shared.reading {
            return bms.socPercent
        }
        return batteryStatus?.soc ?? selectedVehicle?.soc ?? 0
    }

    var displaySocDouble: Double {
        if ExternalBmsManager.shared.isConnected, let bms = ExternalBmsManager.shared.reading {
            return bms.socDouble
        }
        if let s = batteryStatus?.soc { return Double(s) }
        return Double(selectedVehicle?.soc ?? 0)
    }

    var currentBatteryPrefs: VehicleBatteryPreferences {
        guard let v = selectedVehicle else { return VehicleBatteryPreferences() }
        return BatteryAndRangeStore.shared.preferences(for: v.vinNo, accountId: activeAccount?.id ?? "", ownerAccountId: v.ownerAccountId)
    }

    var currentRangeEstimate: ZLinkRangeEstimateResult { cachedRangeEstimate }

    /// 首页与灵动岛/小组件统一展示的剩余续航（严格遵循用户选择的续航来源，O(1) 读缓存！）
    var displayRangeKm: Double { cachedDisplayRangeKm }

    var currentChargeCalibration: ZLinkChargeCalibrationResult { cachedChargeCalibration }

    var currentChargeEta: ZLinkChargeEtaResult? { cachedChargeEta }

    /// 当车况、电池参数、台账或 BMS 更新时集中重算派生续航与充电时间（杜绝 View.body 重复循环计算）
    func recomputeDerivedMetrics() {
        guard let v = selectedVehicle else {
            cachedRangeEstimate = ZLinkRangeEstimateResult(
                fullKm: nil, remainingKm: nil, learningProgressPct: 0, segmentCount: 0,
                totalLearnedSocDrop: 0, standbyRatePctPerDay: 0, whPerKm: nil, kmPerTenPercent: nil,
                drivenKmSinceCharge: nil, usedSocSinceCharge: nil, lowReserve: false, isColdStartBlended: true
            )
            cachedDisplayRangeKm = 0
            cachedChargeCalibration = ZLinkChargeCalibrationResult()
            cachedChargeEta = nil
            cachedLedgerCount = 0
            cachedMonthlyLedger = BatteryLedgerSummary()
            return
        }
        let prefs = currentBatteryPrefs
        let records = BatteryAndRangeStore.shared.records(for: v.vinNo, accountId: activeAccount?.id ?? "", ownerAccountId: v.ownerAccountId)
        if cachedLedgerCount != records.count {
            cachedLedgerCount = records.count
        }
        let liveBms = ExternalBmsManager.shared.isConnected ? ExternalBmsManager.shared.reading : nil
        let isCharging = liveBms?.isCharging ?? v.isCharging
        let soc = displaySocDouble

        let est = ZLinkRangeAndChargeAlgorithms.estimateRange(
            records: records,
            cloudTracks: monthRides,
            currentSoc: soc,
            currentOdometerKm: v.totalMileageKm,
            isCharging: isCharging,
            apiReportedRangeKm: v.rangeKm,
            batteryTotalWh: prefs.ratedWh,
            tireFactor: 1.0
        )
        if cachedRangeEstimate != est {
            cachedRangeEstimate = est
        }

        let monthlyLedger = ZLinkBatteryLedgerEngine.analyzeCurrentMonth(
            records: records,
            ratedKwh: prefs.ratedKwh,
            currentOdometerKm: v.totalMileageKm > 0 ? v.totalMileageKm : nil,
            learnedWhPerKm: est.whPerKm
        )
        if cachedMonthlyLedger != monthlyLedger {
            cachedMonthlyLedger = monthlyLedger
        }

        let newDisplayRange: Double
        switch prefs.rangeMode {
        case .vehicle:
            newDisplayRange = ZLinkRangeAndChargeAlgorithms.round1(v.rangeKm)
        case .custom:
            let usable = ZLinkRangeAndChargeAlgorithms.usableSoc(soc)
            newDisplayRange = ZLinkRangeAndChargeAlgorithms.round1(prefs.customFullRangeKm * usable / 100.0)
        case .estimated:
            newDisplayRange = est.remainingKm ?? ZLinkRangeAndChargeAlgorithms.round1(v.rangeKm)
        }
        if cachedDisplayRangeKm != newDisplayRange {
            cachedDisplayRangeKm = newDisplayRange
        }

        let cal = ZLinkRangeAndChargeAlgorithms.calibrateChargeTime(records: records, batteryTotalWh: prefs.ratedWh)
        if cachedChargeCalibration != cal {
            cachedChargeCalibration = cal
        }

        let newEta: ZLinkChargeEtaResult?
        if isCharging {
            let powerW: Double? = {
                if let bms = liveBms, abs(bms.powerW) >= 20 { return Double(abs(bms.powerW)) }
                if let p = batteryStatus?.powerW, abs(p) >= 20 { return abs(p) }
                if let p = v.powerW, abs(p) >= 20 { return abs(p) }
                return nil
            }()
            newEta = ZLinkRangeAndChargeAlgorithms.estimateChargeEta(
                currentSoc: soc,
                currentPowerW: powerW,
                batteryTotalWh: prefs.ratedWh,
                calibration: cal,
                correctionEnabled: prefs.chargeCorrectionEnabled,
                scale: prefs.chargeTimeScale,
                fallbackMinutes: v.expectFullMinutes
            )
        } else {
            newEta = nil
        }
        if cachedChargeEta != newEta {
            cachedChargeEta = newEta
        }
    }

    // MARK: - 生命周期与轮询

    func onAppAppear() {
        guard isLoggedIn else { return }
        startForegroundLoops()
        Task {
            await refreshAll(silent: false)
        }
    }

    func onScenePhaseChanged(_ phase: ScenePhase) {
        guard isBootstrapped else { return }
        switch phase {
        case .active:
            if isLoggedIn {
                startForegroundLoops()
                consumeSystemSurfaceMailbox()
                ExternalBmsManager.shared.autoConnectIfRemembered(currentVin: selectedVehicle?.vinNo)
                Task { await refreshAll(silent: true) }
            }
        case .background, .inactive:
            autoRefreshTask?.cancel()
            autoRefreshTask = nil
            mailboxPollTask?.cancel()
            mailboxPollTask = nil
            if phase == .background {
                VehicleNotificationBridge.shared.scheduleBackgroundRefreshIfNeeded(prefs: surfacePrefs)
            }
        @unknown default:
            break
        }
    }

    private func startForegroundLoops() {
        if autoRefreshTask == nil {
            autoRefreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard !Task.isCancelled, let self, self.isLoggedIn else { break }
                    await self.refreshAll(silent: true)
                }
            }
        }
        if mailboxPollTask == nil {
            mailboxPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard !Task.isCancelled, let self else { break }
                    self.consumeSystemSurfaceMailbox()
                }
            }
        }
    }

    // MARK: - 账号管理

    func registerLoggedInAccount(_ account: NativeAccount, initialVehicles: [Vehicle]? = nil) async {
        if let idx = accountSnapshot.accounts.firstIndex(where: { $0.id == account.id || (!account.userId.isEmpty && $0.userId == account.userId) }) {
            accountSnapshot.accounts[idx] = account
            accountSnapshot.activeAccountId = accountSnapshot.accounts[idx].id
        } else {
            accountSnapshot.accounts.append(account)
            accountSnapshot.activeAccountId = account.id
        }
        NativeAccountStore.shared.save(accountSnapshot)
        if let initialVehicles, !initialVehicles.isEmpty {
            vehicles = initialVehicles
            preloadVehicleCaches(for: initialVehicles[0])
            selectVehicle(initialVehicles[0])
        }
        startForegroundLoops()
        await refreshAll(silent: false)
    }

    func switchAccount(_ account: NativeAccount) async {
        guard accountSnapshot.activeAccountId != account.id else { return }
        accountSnapshot.activeAccountId = account.id
        NativeAccountStore.shared.save(accountSnapshot)
        await refreshAll(silent: false)
    }

    func removeAccount(_ account: NativeAccount) {
        accountSnapshot.accounts.removeAll { $0.id == account.id }
        if accountSnapshot.activeAccountId == account.id {
            accountSnapshot.activeAccountId = accountSnapshot.accounts.first?.id ?? ""
        }
        NativeAccountStore.shared.save(accountSnapshot)
        if accountSnapshot.accounts.isEmpty {
            vehicles = []
            selectedVehicle = nil
            _ = IosSystemSurfaces.shared.synchronize(payload: "{\"clear\":true}")
        } else {
            Task { await refreshAll(silent: false) }
        }
    }

    func updateGatewayConfig(_ cfg: GatewayConfig) {
        accountSnapshot.gatewayConfig = cfg
        ZeehoCloudClient.shared.gatewayConfig = cfg
        NativeAccountStore.shared.save(accountSnapshot)
        showToast("网关配置已保存")
    }

    func selectVehicle(_ vehicle: Vehicle) {
        preloadVehicleCaches(for: vehicle)
        selectedVehicle = vehicle
        accountSnapshot.selectedVin = vehicle.vinNo
        accountSnapshot.selectedVehicleOwnerId = vehicle.ownerAccountId
        NativeAccountStore.shared.save(accountSnapshot)
        recomputeDerivedMetrics()
        ExternalBmsManager.shared.autoConnectIfRemembered(currentVin: vehicle.vinNo)
        Task { await refreshCurrentVehicleDetail(silent: false) }
    }

    // MARK: - 车况、行程与设置全量刷新

    func refreshAll(silent: Bool) async {
        guard !accountSnapshot.accounts.isEmpty else { return }
        if !silent { isRefreshing = true }
        defer { if !silent { isRefreshing = false } }

        // 汇总所有已登录账号名下的车辆
        var allVehicles: [Vehicle] = []
        for idx in accountSnapshot.accounts.indices {
            var acc = accountSnapshot.accounts[idx]
            if acc.userId.isEmpty, let probed = await ZeehoCloudClient.shared.probeUserId(token: acc.token) {
                acc.userId = probed
                accountSnapshot.accounts[idx] = acc
                NativeAccountStore.shared.save(accountSnapshot)
            }
            do {
                let list = try await ZeehoCloudClient.shared.fetchVehicles(token: acc.token, userId: acc.userId, ownerAccountId: acc.id)
                for v in list {
                    if let existing = selectedVehicle, existing.vinNo == v.vinNo, existing.ownerAccountId == v.ownerAccountId {
                        allVehicles.append(existing.merged(with: v))
                    } else {
                        allVehicles.append(v)
                    }
                }
            } catch ZeehoAPIError.unauthorized {
                if acc.id == accountSnapshot.activeAccountId {
                    errorBanner = "\(acc.displayTitle) 登录已过期，请在设置中重新登录"
                }
            } catch {
                // 下拉松手或切页触发的任务取消属于正常行为，绝不弹出 CancellationError 报错横幅
                if Self.isCancellationError(error) {
                    continue
                }
                if !silent {
                    errorBanner = error.localizedDescription
                }
            }
        }

        if !allVehicles.isEmpty {
            vehicles = allVehicles
            errorBanner = nil
            if let sel = allVehicles.first(where: { $0.vinNo == accountSnapshot.selectedVin && $0.ownerAccountId == accountSnapshot.selectedVehicleOwnerId })
                ?? allVehicles.first(where: { $0.vinNo == accountSnapshot.selectedVin })
                ?? allVehicles.first {
                preloadVehicleCaches(for: sel)
                selectedVehicle = sel
                accountSnapshot.selectedVin = sel.vinNo
                accountSnapshot.selectedVehicleOwnerId = sel.ownerAccountId
                NativeAccountStore.shared.save(accountSnapshot)
            }
        }

        await refreshCurrentVehicleDetail(silent: silent)
    }

    func refreshCurrentVehicleDetail(silent: Bool) async {
        guard let vehicle = selectedVehicle,
              let ownerAcc = accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? activeAccount else { return }

        preloadVehicleCaches(for: vehicle)

        // 先导入小组件后台采样的历史点
        if let ownerObj = makeSystemOwner(for: vehicle, ownerAccount: ownerAcc) {
            BatteryAndRangeStore.shared.importWidgetAppGroupSamples(for: vehicle.vinNo, expectedOwnerID: ownerObj.ownerIdentifierString)
        }

        // 使用独立堆分配 Task 并发请求，彻底规避 Xcode 26.2 + iOS 27 async let 栈释放崩溃（_swift_task_dealloc_specific）
        let vin = vehicle.vinNo
        let builtInTire = vehicle.builtInTirePressure
        let token = ownerAcc.token
        let userId = ownerAcc.userId
        let ownerId = ownerAcc.id
        let rideMonth = selectedRideMonth

        let detailTask = Task<Vehicle?, Never> {
            do {
                return try await ZeehoCloudClient.shared.fetchVehicleDetail(vin: vin, token: token, userId: userId, ownerAccountId: ownerId)
            } catch {
                return nil
            }
        }
        let batteryTask = Task<BatteryStatus?, Never> {
            do {
                return try await ZeehoCloudClient.shared.fetchBatteryInfo(vin: vin, token: token, userId: userId)
            } catch {
                return nil
            }
        }
        let tireTask = Task<TireStatus?, Never> {
            await ZeehoCloudClient.shared.fetchTireStatus(vin: vin, builtIn: builtInTire, token: token, userId: userId)
        }
        let rideSummaryTask = Task<RideSummaryStats, Never> {
            await ZeehoCloudClient.shared.fetchRideSummary(vin: vin, monthDate: rideMonth, token: token, userId: userId)
        }
        let serviceTask = Task<VehicleServiceStatus, Never> {
            await ZeehoCloudClient.shared.fetchVehicleServiceStatus(vin: vin, token: token, userId: userId)
        }
        let msgTask = Task<[MessageItem], Never> {
            await ZeehoCloudClient.shared.fetchMessages(kind: 3, page: 1, token: token, userId: userId)
        }

        let detail = await detailTask.value
        let bat = await batteryTask.value
        let tire = await tireTask.value
        let rSum = await rideSummaryTask.value
        let svc = await serviceTask.value
        let latestVehicleMsgs = await msgTask.value
        if !latestVehicleMsgs.isEmpty {
            messages = latestVehicleMsgs
        }

        var merged = vehicle
        if let detail {
            merged = vehicle.merged(with: detail)
            selectedVehicle = merged
            if let idx = vehicles.firstIndex(where: { $0.id == merged.id }) {
                vehicles[idx] = merged
            }
        }
        if let bat { batteryStatus = bat }
        if let tire { tireStatus = tire }
        rideSummary = rSum
        if !svc.endDateText.isEmpty || svc.daysLeft != nil {
            vehicleServiceStatus = svc
        }

        let liveBms = ExternalBmsManager.shared.isConnected ? ExternalBmsManager.shared.reading : nil
        BatteryAndRangeStore.shared.recordObservation(vehicle: merged, battery: bat, liveBms: liveBms)
        recomputeDerivedMetrics()
        ExternalBmsManager.shared.autoConnectIfRemembered(currentVin: merged.vinNo)

        // 同步 App Group 续航偏好与小组件/单实例灵动岛
        let prefs = currentBatteryPrefs
        BatteryAndRangeStore.shared.syncWidgetRangePreference(vin: merged.vinNo, prefs: prefs, estimate: currentRangeEstimate)
        synchronizeWidgetsAndLiveActivity()

        // 推送极核云端新车辆消息与关键车况变更至 iPhone 通知中心（同步镜像至 Apple Watch）
        VehicleNotificationBridge.shared.processUpdate(
            vehicle: merged,
            socPercent: displaySocPercent,
            rangeKm: displayRangeKm,
            isCharging: liveBms?.isCharging ?? merged.isCharging,
            messages: latestVehicleMsgs,
            prefs: surfacePrefs
        )

        if monthRides.isEmpty {
            await reloadMonthRides(month: selectedRideMonth, preloadedSummary: rSum)
        }
    }

    func reloadMonthRides(month: Date, preloadedSummary: RideSummaryStats? = nil) async {
        selectedRideMonth = month
        guard let vehicle = selectedVehicle,
              let ownerAcc = accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? activeAccount else { return }
        let vin = vehicle.vinNo
        let token = ownerAcc.token
        let userId = ownerAcc.userId

        // 第一步：获取当月每日骑行记录（myRideInfo.rideRecordList）+ 月度分析（analyse/analyse）
        let sum: RideSummaryStats
        if let preloadedSummary, ZeehoCloudClient.formatDate(month, "yyyy.MM") == ZeehoCloudClient.formatDate(Date(), "yyyy.MM"), !preloadedSummary.monthDays.isEmpty {
            sum = preloadedSummary
        } else {
            sum = await ZeehoCloudClient.shared.fetchRideSummary(vin: vin, monthDate: month, token: token, userId: userId)
        }
        rideSummary = sum
        let monthKey = ZeehoCloudClient.formatDate(month, "yyyy-MM")
        if !sum.monthDays.isEmpty {
            rideDaysByMonth[monthKey] = sum.monthDays
        }

        // 第二步：按有骑行记录的真实日期拉取 ridetrack_v2 全量分段轨迹
        let tracks = await ZeehoCloudClient.shared.fetchRideTracks(
            vin: vin,
            monthDate: month,
            activeDays: sum.monthDays,
            token: token,
            userId: userId
        )
        monthRides = tracks
        recomputeDerivedMetrics()
    }

    /// 加载近 12 个月的每日骑行汇总（专供原版几何面板「行程 → 年」热力图与月度趋势柱状图，带 VIN 级缓存）
    func reloadYearRidesIfNeeded(force: Bool = false) async {
        guard let vehicle = selectedVehicle,
              let ownerAcc = accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? activeAccount else { return }
        let vin = vehicle.vinNo
        if !force && yearRideLoadedVin == vin && !yearRideDays.isEmpty { return }
        isLoadingYearRides = true
        defer { isLoadingYearRides = false }

        let cal = Calendar.current
        let now = Date()
        var monthDates: [Date] = []
        for offset in stride(from: 11, through: 0, by: -1) {
            if let d = cal.date(byAdding: .month, value: -offset, to: now) {
                monthDates.append(d)
            }
        }

        let token = ownerAcc.token
        let userId = ownerAcc.userId
        var byMonth = rideDaysByMonth
        // 并发度受控的分批独立 Task（每次 4 个月，零 async let / withTaskGroup）
        var idx = 0
        while idx < monthDates.count {
            let batch = Array(monthDates[idx..<min(idx + 4, monthDates.count)])
            var tasks: [(String, Task<[RideDayRecord], Never>)] = []
            for mDate in batch {
                let mKey = ZeehoCloudClient.formatDate(mDate, "yyyy-MM")
                if !force, let cached = byMonth[mKey], !cached.isEmpty {
                    continue
                }
                let t = Task<[RideDayRecord], Never> {
                    await ZeehoCloudClient.shared.fetchRideMonthDaysOnly(vin: vin, monthDate: mDate, token: token, userId: userId)
                }
                tasks.append((mKey, t))
            }
            for (mKey, t) in tasks {
                let rows = await t.value
                byMonth[mKey] = rows
            }
            idx += 4
        }

        rideDaysByMonth = byMonth
        var mergedByDate: [String: RideDayRecord] = [:]
        for mDate in monthDates {
            let mKey = ZeehoCloudClient.formatDate(mDate, "yyyy-MM")
            for day in byMonth[mKey] ?? [] {
                mergedByDate[day.dateDash] = day
            }
        }
        yearRideDays = mergedByDate.values.sorted { $0.dateDash > $1.dateDash }
        yearRideLoadedVin = vin
    }

    /// 单独刷新某一天（如今日行程）的全部轨迹段
    func reloadDayRides(dateDash: String) async {
        guard let vehicle = selectedVehicle,
              let ownerAcc = accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? activeAccount else { return }
        let dayDot = dateDash.replacingOccurrences(of: "-", with: ".")
        let dayTracks = await ZeehoCloudClient.shared.fetchRideTracksForDate(
            vin: vehicle.vinNo,
            dateDash: dateDash,
            token: ownerAcc.token,
            userId: ownerAcc.userId
        )
        var merged = monthRides.filter { $0.dayKey != dayDot }
        merged.append(contentsOf: dayTracks)
        monthRides = merged.sorted {
            if $0.dayKey != $1.dayKey { return $0.dayKey > $1.dayKey }
            return $0.startTimeText > $1.startTimeText
        }
        recomputeDerivedMetrics()
    }

    func reloadVehicleSettings() async {
        guard let vehicle = selectedVehicle,
              let ownerAcc = accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? activeAccount else { return }
        let vin = vehicle.vinNo
        let token = ownerAcc.token
        let userId = ownerAcc.userId

        let mapTask = Task<SendableJSONBox, Never> {
            do {
                let dict = try await ZeehoCloudClient.shared.fetchVehicleSettings(vin: vin, token: token, userId: userId)
                return SendableJSONBox(value: dict)
            } catch {
                return SendableJSONBox(value: nil)
            }
        }
        let capsTask = Task<VehicleCapabilities, Never> {
            await ZeehoCloudClient.shared.fetchVehicleCapabilities(vin: vin, token: token, userId: userId)
        }
        let powersTask = Task<[ChargePowerOptionItem], Never> {
            await ZeehoCloudClient.shared.fetchChargePowerOptions(vin: vin, token: token, userId: userId)
        }

        let map = (await mapTask.value).value
        let caps = await capsTask.value
        let powers = await powersTask.value
        if let map {
            vehicleSettingsMap = map
            if let vLow = JSONValue.int(map["lowPower"]), (5...50).contains(vLow),
               UserDefaults.standard.object(forKey: "zeehocoui.native.user_low_soc_override.v1") == nil,
               surfacePrefs.lowSocThreshold != vLow {
                surfacePrefs.lowSocThreshold = vLow
            }
        }
        if caps.hasLoaded { vehicleCapabilities = caps }
        if !powers.isEmpty { chargePowerOptions = powers }

        let modes = await ZeehoCloudClient.shared.fetchDrivingModes(
            vin: vin,
            settingsMap: vehicleSettingsMap,
            token: token,
            userId: userId
        )
        if !modes.isEmpty { drivingModes = modes }
    }

    /// 综合实车座垫状态与远程「开座垫」即时触发窗口，驱动首页 3D 车模 55° 座垫开合动画与状态胶囊
    func isSeatVisuallyOpen(for vehicle: Vehicle) -> Bool {
        if vehicle.isSeatClosed == false { return true }
        let key = vehicle.vinNo.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let until = remoteSeatOpenHoldUntilByVin[key], until > Date() {
            return true
        }
        return false
    }

    func executeRemoteControl(_ action: ZeehoCloudClient.RemoteControlAction) async {
        guard let vehicle = selectedVehicle,
              let ownerAcc = accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? activeAccount else { return }
        isControlling = true
        defer { isControlling = false }
        do {
            let msg = try await ZeehoCloudClient.shared.sendRemoteControl(vin: vehicle.vinNo, action: action, token: ownerAcc.token, userId: ownerAcc.userId)
            VehicleNotificationBridge.shared.markLocalControlInitiated(vin: vehicle.vinNo)
            showToast(msg)
            applyOptimisticControlFeedback(action: action, vin: vehicle.vinNo)
            synchronizeWidgetsAndLiveActivity()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await refreshCurrentVehicleDetail(silent: true)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    /// 远程控车指令确认送达后立即更新本地视觉状态（开座垫立即触发首页 3D 车模 55° 展开动作并平滑保持 10 秒，随后与实车传感器自动同步）
    private func applyOptimisticControlFeedback(action: ZeehoCloudClient.RemoteControlAction, vin: String) {
        let vinKey = vin.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch action {
        case .openSeat:
            let holdDuration: TimeInterval = 10.0
            remoteSeatOpenHoldUntilByVin[vinKey] = Date().addingTimeInterval(holdDuration)
            if var cur = selectedVehicle, cur.vinNo.caseInsensitiveCompare(vin) == .orderedSame {
                cur.isSeatClosed = false
                selectedVehicle = cur
            }
            if let idx = vehicles.firstIndex(where: { $0.vinNo.caseInsensitiveCompare(vin) == .orderedSame }) {
                vehicles[idx].isSeatClosed = false
            }
            seatHoldClearTasks[vinKey]?.cancel()
            seatHoldClearTasks[vinKey] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(holdDuration * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.remoteSeatOpenHoldUntilByVin.removeValue(forKey: vinKey)
                self.seatHoldClearTasks.removeValue(forKey: vinKey)
                await self.refreshCurrentVehicleDetail(silent: true)
            }
        case .unlock:
            if var cur = selectedVehicle, cur.vinNo.caseInsensitiveCompare(vin) == .orderedSame {
                cur.isLocked = false
                selectedVehicle = cur
            }
            if let idx = vehicles.firstIndex(where: { $0.vinNo.caseInsensitiveCompare(vin) == .orderedSame }) {
                vehicles[idx].isLocked = false
            }
        case .lock:
            if var cur = selectedVehicle, cur.vinNo.caseInsensitiveCompare(vin) == .orderedSame {
                cur.isLocked = true
                selectedVehicle = cur
            }
            if let idx = vehicles.firstIndex(where: { $0.vinNo.caseInsensitiveCompare(vin) == .orderedSame }) {
                vehicles[idx].isLocked = true
            }
        case .findFlash, .findHorn:
            break
        }
    }

    // MARK: - 3D 车模与涂装偏好管理

    /// 纯只读读取 3D/2D 外观偏好（绝不在 SwiftUI View.body 渲染期写入 @Published）
    func artworkPreference(for vin: String) -> VehicleArtworkPreference {
        let key = vin.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let cached = artworkByVin[key] { return cached }
        if let data = UserDefaults.standard.data(forKey: artworkKeyPrefix + key),
           let decoded = try? JSONDecoder().decode(VehicleArtworkPreference.self, from: data) {
            return decoded
        }
        return VehicleArtworkPreference()
    }

    /// 在选中车辆或刷新前预热外观与电池缓存，避免 View.body 期间触发 @Published 变更
    func preloadVehicleCaches(for vehicle: Vehicle) {
        let key = vehicle.vinNo.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !key.isEmpty, artworkByVin[key] == nil {
            if let data = UserDefaults.standard.data(forKey: artworkKeyPrefix + key),
               let decoded = try? JSONDecoder().decode(VehicleArtworkPreference.self, from: data) {
                artworkByVin[key] = decoded
            } else {
                artworkByVin[key] = VehicleArtworkPreference()
            }
        }
        BatteryAndRangeStore.shared.preload(
            for: vehicle.vinNo,
            accountId: activeAccount?.id ?? "",
            ownerAccountId: vehicle.ownerAccountId
        )
    }

    func saveArtworkPreference(_ pref: VehicleArtworkPreference, for vin: String) {
        let key = vin.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !key.isEmpty else { return }
        artworkByVin[key] = pref
        if let data = try? JSONEncoder().encode(pref) {
            UserDefaults.standard.set(data, forKey: artworkKeyPrefix + key)
            UserDefaults.standard.synchronize()
        }
        NotificationCenter.default.post(name: Notification.Name("ZeehoArtworkPreferenceDidChange"), object: key)
    }

    // MARK: - 桌面小组件与单实例灵动岛同步（对接 SystemSurfacesBridge.swift）

    private func makeSystemOwner(for vehicle: Vehicle, ownerAccount: NativeAccount) -> SystemSnapshotOwner? {
        guard let active = activeAccount else { return nil }
        let rawVinHash = GatewaySigner.sha256Hex("\(active.id)\u{0000}\(ownerAccount.id)\u{0000}\(ownerAccount.userId)\u{0000}\(vehicle.vinNo)")
        let rawAccHash = GatewaySigner.sha256Hex("\(active.id)\u{0000}\(active.userId)")
        let safeScope = vehicle.vinSuffix.filter { $0.isLetter || $0.isNumber }
        let owner = SystemSnapshotOwner(
            scopeID: safeScope.isEmpty ? "vehicle" : safeScope,
            accountVINHash: rawVinHash,
            accountHash: rawAccHash
        )
        return owner.isValid ? owner : nil
    }

    func synchronizeWidgetsAndLiveActivity() {
        guard surfacePrefs.enabled,
              let vehicle = selectedVehicle,
              let ownerAcc = accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? activeAccount,
              let owner = makeSystemOwner(for: vehicle, ownerAccount: ownerAcc) else {
            if !surfacePrefs.enabled {
                _ = IosSystemSurfaces.shared.synchronize(payload: "{\"clear\":true}")
            }
            return
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let liveBms = ExternalBmsManager.shared.isConnected ? ExternalBmsManager.shared.reading : nil
        let isCharging = liveBms?.isCharging ?? vehicle.isCharging
        let voltage = liveBms?.voltageV ?? batteryStatus?.voltage ?? vehicle.voltage
        let rawCurrent = liveBms?.currentA ?? batteryStatus?.current ?? vehicle.current
        let rawPower = liveBms.map { Double($0.powerW) } ?? batteryStatus?.powerW ?? vehicle.powerW
        // 充电态下部分蓝牙保护板（如蚂蚁 BMS）与车机上报负向电流/功率，实时活动与桌面小组件统一展示为正值
        let current = isCharging ? rawCurrent.map(abs) : rawCurrent
        let power: Double? = {
            if let p = rawPower, abs(p) > 0.5 {
                return isCharging ? abs(p) : p
            }
            if isCharging, let v = voltage, let c = current, abs(v * c) > 0.5 {
                return abs(v * c)
            }
            return rawPower
        }()
        let unreadCount = messages.filter { !$0.isRead }.count

        let safeName = String(
            vehicle.name.filter { ch in
                !ch.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            }.prefix(36)
        )
        let suffixRaw = String(vehicle.vinSuffix.filter { $0.isLetter || $0.isNumber }.suffix(6))
        let validSuffix: String? = (4...6).contains(suffixRaw.count) ? suffixRaw : nil

        // 统一使用与车机「低电量告警阈值」联动的提醒阈值，并写入 App Group 供小组件/灵动岛后台共享
        let effectiveLowSoc = max(5, min(50, surfacePrefs.lowSocThreshold))
        if let defaults = UserDefaults(suiteName: AppGroup.current()) {
            defaults.set(effectiveLowSoc, forKey: "zeehocoui.ios.widget-low-soc.v1")
        }

        let vSnap = SystemVehicleSnapshot(
            name: safeName.isEmpty ? "AE3 Pro" : safeName,
            vinDisplaySuffix: validSuffix,
            socPercent: displaySocDouble,
            socUpdatedAt: nowMs,
            charging: isCharging,
            chargingUpdatedAt: nowMs,
            chargeProgressPercent: vehicle.chargeProgressPercent.map(Double.init),
            chargeProgressUpdatedAt: vehicle.chargeProgressPercent != nil ? nowMs : nil,
            updatedAt: nowMs,
            voltage: voltage,
            current: current,
            power: power,
            lockState: vehicle.isLocked ? 1 : 0,
            seatState: vehicle.isSeatClosed.map { $0 ? 1 : 0 },
            online: vehicle.isOnline ? 1 : 0,
            todayMileKm: rideSummary.todayMileageKm,
            lastMileKm: rideSummary.lastMileageKm,
            lastRideMinutes: Double(rideSummary.lastMinutes),
            totalMileKm: vehicle.totalMileageKm,
            rangeKm: displayRangeKm,
            integral: pointsDashboard.totalPoints > 0 ? Double(pointsDashboard.totalPoints) : nil,
            unread: unreadCount,
            tireFrontBar: tireStatus?.frontBar,
            tireRearBar: tireStatus?.rearBar,
            tireFrontTemp: tireStatus?.frontTempC,
            tireRearTemp: tireStatus?.rearTempC,
            statsUpdatedAt: nowMs,
            dualDisplay: currentBatteryPrefs.dualBatteryDisplay,
            signalLevel: vehicle.signalLevel,
            lowSocThreshold: effectiveLowSoc
        )

        let gaugeSnap: SystemGaugeSnapshot? = ZeehoBleVehicleManager.shared.isGaugeStreaming
            ? SystemGaugeSnapshot(
                source: ZeehoBleVehicleManager.shared.gpsSpeedMode == .off ? .ble : .gps,
                speedKph: Double(ZeehoBleVehicleManager.shared.effectiveGaugeSpeedKph),
                updatedAt: nowMs
            )
            : nil

        let snapshot = SystemSnapshot(
            owner: owner,
            capturedAt: nowMs,
            expiresAt: nowMs + SystemSnapshot.maxLifetimeMs,
            vehicle: vSnap,
            ride: nil,
            gauge: gaugeSnap
        )

        let cfg = ZeehoCloudClient.shared.gatewayConfig
        let cred: WidgetCredential? = surfacePrefs.independentRefreshEnabled
            ? WidgetCredential(
                ownerID: owner.ownerIdentifierString,
                vin: vehicle.vinNo,
                token: ownerAcc.token,
                appID: cfg.appId,
                appSecret: cfg.appSecret,
                updatedAt: nowMs
            )
            : nil

        struct OutgoingAppearance: Encodable {
            let showName: Bool
            let showTime: Bool
            let darkMode: Int
            let statsHidden: Bool
        }
        struct OutgoingConfig: Encodable {
            let enabled: Bool
            let dualDisplay: Bool
            let settings: OutgoingAppearance
            let liveVehicle: Bool
            let liveCharging: Bool
            let independentRefreshEnabled: Bool
            let keepAliveMode: String
        }
        struct OutgoingEnvelope: Encodable {
            let snapshot: SystemSnapshot
            let configuration: OutgoingConfig
            let credential: WidgetCredential?
            let credentialApproved: Bool
            let chargingHint: Bool
            let vehicleArtURL: String?
        }

        let envelope = OutgoingEnvelope(
            snapshot: snapshot,
            configuration: OutgoingConfig(
                enabled: true,
                dualDisplay: currentBatteryPrefs.dualBatteryDisplay,
                settings: OutgoingAppearance(
                    showName: surfacePrefs.showVehicleName,
                    showTime: surfacePrefs.showUpdateTime,
                    darkMode: appearanceMode.widgetDarkModeCode,
                    statsHidden: false
                ),
                liveVehicle: surfacePrefs.liveVehicleActivity,
                liveCharging: surfacePrefs.liveChargingActivity,
                independentRefreshEnabled: surfacePrefs.independentRefreshEnabled,
                keepAliveMode: surfacePrefs.keepAliveMode
            ),
            credential: cred,
            credentialApproved: surfacePrefs.independentRefreshEnabled,
            chargingHint: isCharging,
            vehicleArtURL: vehicle.vehiclePicUrl
        )

        if let data = try? JSONEncoder().encode(envelope),
           let jsonString = String(data: data, encoding: .utf8) {
            _ = IosSystemSurfaces.shared.synchronize(payload: jsonString)
        }
    }

    private func consumeSystemSurfaceMailbox() {
        // 若冷启动尚未拉回车辆列表，先暂不消费小组件控车指令，待 refreshAll 完成后立即弹出确认弹窗
        guard isLoggedIn, selectedVehicle != nil else { return }
        while let raw = IosSystemSurfaces.shared.pollAction(),
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = obj["action"] as? String {
            if action == "background_refresh" {
                Task { await refreshCurrentVehicleDetail(silent: true) }
            } else if ["unlock", "lock", "horn", "seat", "loud"].contains(action) {
                pendingWidgetCommand = action
            }
        }
    }

    func showToast(_ text: String) {
        if text.contains("失败") || text.contains("错误") || text.contains("异常") || text.contains("无法") || text.contains("未发现") || text.contains("过期") {
            AppleHaptics.error()
        } else if text.contains("请") || text.contains("提示") || text.contains("确认") {
            AppleHaptics.warning()
        } else if text.contains("成功") || text.contains("已") || text.contains("完成") || text.contains("保存") {
            AppleHaptics.success()
        } else {
            AppleHaptics.light()
        }
        toastMessage = text
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if self?.toastMessage == text {
                self?.toastMessage = nil
            }
        }
    }
}

// MARK: - iPhone 系统通知中心推送引擎（云端新消息 + 充满/低电/异动提醒 + BGAppRefreshTask 后台拉取，自动镜像至 Apple Watch）

final class VehicleNotificationBridge: NSObject, UNUserNotificationCenterDelegate {
    static let shared = VehicleNotificationBridge()
    static let bgRefreshTaskIdentifier = "io.github.Tam.zeehocoui.ios.message-refresh"

    private let seenMessageIdsKey = "zeehocoui.notify.seen_msg_ids.v1"
    private let baselineReadyKey = "zeehocoui.notify.baseline_ready.v1"
    private let statePrefix = "zeehocoui.notify.state.v1."
    private let lock = NSLock()
    private var configured = false
    private var recentLocalControlAtByVin: [String: Date] = [:]

    private struct CachedVehicleNotifyState: Codable {
        var wasCharging: Bool
        var wasLocked: Bool
        var wasSeatClosed: Bool?
        var lowBatteryAlerted: Bool
        var chargeCompleteAlerted: Bool
    }

    private override init() {
        super.init()
    }

    func configureOnLaunch() {
        lock.lock()
        if configured {
            lock.unlock()
            return
        }
        configured = true
        lock.unlock()

        UNUserNotificationCenter.current().delegate = self
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.bgRefreshTaskIdentifier, using: nil) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self?.handleBackgroundRefreshTask(refreshTask)
        }
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await withCheckedContinuation { cont in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                cont.resume(returning: settings.authorizationStatus)
            }
        }
    }

    func requestAuthorization() async -> Bool {
        await withCheckedContinuation { cont in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                cont.resume(returning: granted)
            }
        }
    }

    func markLocalControlInitiated(vin: String) {
        let key = vin.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !key.isEmpty else { return }
        lock.lock()
        recentLocalControlAtByVin[key] = Date()
        lock.unlock()
    }

    func scheduleBackgroundRefreshIfNeeded(prefs: SystemSurfacePreferences) {
        guard prefs.notificationsEnabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.bgRefreshTaskIdentifier)
            return
        }
        let req = BGAppRefreshTaskRequest(identifier: Self.bgRefreshTaskIdentifier)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(req)
    }

    func sendTestNotification(vehicleName: String) {
        let content = UNMutableNotificationContent()
        content.title = "\(vehicleName) · 通知中心推送已就绪"
        content.body = "后续收到新的车辆告警、充满电、低电量或车锁/座垫变更时，将自动推送到 iPhone 通知中心并同步至 Apple Watch。"
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1.5, repeats: false)
        let req = UNNotificationRequest(identifier: "zeeho-test-\(UUID().uuidString)", content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    func processUpdate(
        vehicle: Vehicle,
        socPercent: Int,
        rangeKm: Double,
        isCharging: Bool,
        messages: [MessageItem],
        prefs: SystemSurfacePreferences
    ) {
        let vinKey = vehicle.vinNo.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !vinKey.isEmpty else { return }

        // 1. 维护并推送极核云端新增未读车辆消息（首次拉取只建基线，绝不拿旧消息轰炸通知栏）
        let d = UserDefaults.standard
        var seen = Set(d.stringArray(forKey: seenMessageIdsKey) ?? [])
        let baselineReady = d.bool(forKey: baselineReadyKey)
        if !messages.isEmpty {
            if !baselineReady {
                for m in messages { seen.insert(m.id) }
                d.set(Array(seen.suffix(200)), forKey: seenMessageIdsKey)
                d.set(true, forKey: baselineReadyKey)
            } else {
                var newlyDelivered = 0
                for m in messages where !seen.contains(m.id) {
                    seen.insert(m.id)
                    if prefs.notificationsEnabled && prefs.notifyCloudMessages && !m.isRead && newlyDelivered < 3 {
                        newlyDelivered += 1
                        deliverNotification(
                            id: "zeeho-msg-\(m.id)",
                            title: "\(vehicle.name) · \(m.title.isEmpty ? "车辆消息" : m.title)",
                            body: m.content.isEmpty ? m.title : m.content
                        )
                    }
                }
                d.set(Array(seen.suffix(200)), forKey: seenMessageIdsKey)
            }
        }

        // 2. 检测本地关键车况变更（充满电 / 低电量 / 车锁或座垫被开启）
        let stateKey = statePrefix + vinKey
        let previous: CachedVehicleNotifyState? = d.data(forKey: stateKey).flatMap {
            try? JSONDecoder().decode(CachedVehicleNotifyState.self, from: $0)
        }
        let lowThreshold = max(5, min(50, prefs.lowSocThreshold))

        var next = previous ?? CachedVehicleNotifyState(
            wasCharging: isCharging,
            wasLocked: vehicle.isLocked,
            wasSeatClosed: vehicle.isSeatClosed,
            lowBatteryAlerted: (!isCharging && socPercent <= lowThreshold),
            chargeCompleteAlerted: (isCharging && socPercent >= 100)
        )

        if let prev = previous, prefs.notificationsEnabled {
            // 充满电提醒
            if prefs.notifyChargeComplete {
                let reachedFullWhileCharging = isCharging && socPercent >= 100 && !prev.chargeCompleteAlerted
                let finishedNearFull = prev.wasCharging && !isCharging && socPercent >= 98 && !prev.chargeCompleteAlerted
                if reachedFullWhileCharging || finishedNearFull {
                    next.chargeCompleteAlerted = true
                    deliverNotification(
                        id: "zeeho-charge-full-\(vinKey)",
                        title: "\(vehicle.name) 已充满电",
                        body: String(format: "当前电量 %d%%，预估续航 %.1f km，可拔下充电器。", socPercent, rangeKm)
                    )
                } else if socPercent < 95 {
                    next.chargeCompleteAlerted = false
                }
            }

            // 低电量提醒
            if prefs.notifyLowBattery {
                if !isCharging && socPercent > 0 && socPercent <= lowThreshold && !prev.lowBatteryAlerted {
                    next.lowBatteryAlerted = true
                    deliverNotification(
                        id: "zeeho-low-soc-\(vinKey)",
                        title: "\(vehicle.name) 电量偏低（\(socPercent)%）",
                        body: String(format: "已低于设定的 %d%% 提醒阈值，当前预估续航 %.1f km，请及时充电。", lowThreshold, rangeKm)
                    )
                } else if isCharging || socPercent >= lowThreshold + 5 {
                    next.lowBatteryAlerted = false
                }
            }

            // 车辆解锁 / 座垫被打开提醒（过滤用户 25 秒内主动通过 App 发出的远程控车）
            if prefs.notifySecurityEvents && !wasRecentlyLocallyControlled(vinKey: vinKey) {
                if prev.wasLocked && !vehicle.isLocked {
                    deliverNotification(
                        id: "zeeho-unlocked-\(vinKey)-\(Int(Date().timeIntervalSince1970))",
                        title: "\(vehicle.name) 已解锁",
                        body: "检测到车辆状态由「已关锁」变为「未关锁」。"
                    )
                }
                if prev.wasSeatClosed == true && vehicle.isSeatClosed == false {
                    deliverNotification(
                        id: "zeeho-seat-open-\(vinKey)-\(Int(Date().timeIntervalSince1970))",
                        title: "\(vehicle.name) 座垫已打开",
                        body: "检测到车辆座垫状态变为未锁，如非本人操作请留意车辆安全。"
                    )
                }
            }
        }

        next.wasCharging = isCharging
        next.wasLocked = vehicle.isLocked
        next.wasSeatClosed = vehicle.isSeatClosed
        if let encoded = try? JSONEncoder().encode(next) {
            d.set(encoded, forKey: stateKey)
        }
    }

    private func wasRecentlyLocallyControlled(vinKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let at = recentLocalControlAtByVin[vinKey] else { return false }
        return Date().timeIntervalSince(at) < 25.0
    }

    private func deliverNotification(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func handleBackgroundRefreshTask(_ task: BGAppRefreshTask) {
        let prefs = loadSavedSurfacePrefs()
        scheduleBackgroundRefreshIfNeeded(prefs: prefs)
        guard prefs.notificationsEnabled else {
            task.setTaskCompleted(success: true)
            return
        }

        let work = Task {
            let (snap, _) = NativeAccountStore.shared.loadOrMigrate()
            guard let acc = snap.accounts.first(where: { $0.id == snap.selectedVehicleOwnerId })
                ?? snap.accounts.first(where: { $0.id == snap.activeAccountId })
                ?? snap.accounts.first,
                !acc.token.isEmpty else {
                task.setTaskCompleted(success: true)
                return
            }
            ZeehoCloudClient.shared.gatewayConfig = snap.gatewayConfig
            let vin = snap.selectedVin
            guard !vin.isEmpty else {
                task.setTaskCompleted(success: true)
                return
            }
            let detail = try? await ZeehoCloudClient.shared.fetchVehicleDetail(
                vin: vin,
                token: acc.token,
                userId: acc.userId,
                ownerAccountId: acc.id
            )
            let msgs = await ZeehoCloudClient.shared.fetchMessages(kind: 3, page: 1, token: acc.token, userId: acc.userId)
            if let detail {
                self.processUpdate(
                    vehicle: detail,
                    socPercent: detail.soc,
                    rangeKm: detail.rangeKm,
                    isCharging: detail.isCharging,
                    messages: msgs,
                    prefs: prefs
                )
            }
            task.setTaskCompleted(success: detail != nil)
        }

        task.expirationHandler = {
            work.cancel()
        }
    }

    private func loadSavedSurfacePrefs() -> SystemSurfacePreferences {
        if let data = UserDefaults.standard.data(forKey: "zeehocoui.native.surface_prefs.v1"),
           let decoded = try? JSONDecoder().decode(SystemSurfacePreferences.self, from: data) {
            return decoded
        }
        return SystemSurfacePreferences()
    }

    // App 在前台时也以横幅和声音呈现系统通知（方便即时看到测试通知与车辆告警）
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}
