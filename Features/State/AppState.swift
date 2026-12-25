import Foundation
import SwiftUI
import WidgetKit

/// 全局主状态容器（驱动 5 大模块并同步桌面小组件与灵动岛）
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    enum AppearanceMode: String, CaseIterable, Identifiable {
        case dark = "默认纯黑"
        case light = "浅色"
        case system = "跟随系统"

        var id: String { rawValue }
        var colorScheme: ColorScheme? {
            switch self {
            case .dark: return .dark
            case .light: return .light
            case .system: return nil
            }
        }
    }

    enum RearTireSpec: String, CaseIterable, Identifiable {
        case stock90_90_10 = "90/90-10 · 原厂"
        case mod100_90_10 = "100/90-10 · +6.8%"
        case mod110_80_10 = "110/80-10 · +4.2%"
        case mod100_80_10 = "100/80-10 · +3.4%"

        var id: String { rawValue }
        var factor: Double {
            switch self {
            case .stock90_90_10: return 1.0
            case .mod100_90_10: return 1.068
            case .mod110_80_10: return 1.042
            case .mod100_80_10: return 1.034
            }
        }
    }

    @Published var appearanceMode: AppearanceMode {
        didSet { UserDefaults.standard.set(appearanceMode.rawValue, forKey: appearanceKey) }
    }
    @Published var rearTireSpec: RearTireSpec {
        didSet { UserDefaults.standard.set(rearTireSpec.rawValue, forKey: rearTireKey) }
    }
    @Published var tireCorrectionEnabled: Bool {
        didSet { UserDefaults.standard.set(tireCorrectionEnabled, forKey: tireCorrKey) }
    }
    @Published var customVehicleImageData: Data?
    @Published var isLoggedIn: Bool
    @Published var vehicles: [Vehicle] = []
    @Published var selectedVin: String? {
        didSet {
            UserDefaults.standard.set(selectedVin, forKey: selectedVinKey)
        }
    }
    @Published var batteryStatus: BatteryStatus?
    @Published var tireStatus: TireStatus?
    @Published var vehicleSettingsRaw: [String: Any] = [:]
    @Published var pointsDashboard: PointsDashboard = PointsDashboard()
    @Published var rideSummary: RideSummaryStats = RideSummaryStats()
    @Published var rideTracks: [RideTrack] = []
    @Published var selectedRideMonth: Date = Date()

    @Published var isLoadingVehicle = false
    @Published var isLoadingSettings = false
    @Published var isLoadingPoints = false
    @Published var isLoadingRides = false
    @Published var busyControlLabel: String?
    @Published var busySettingKey: String?
    @Published var toastMessage: String?
    @Published var errorMessage: String?
    @Published var lastUpdatedAt: Date?

    private let api = ZeehoAPIClient.shared
    private let selectedVinKey = "zeeholite.selectedVin.v1"
    private let appearanceKey = "zeeholite.appearance.v2"
    private let rearTireKey = "zeeholite.rearTire.v1"
    private let tireCorrKey = "zeeholite.tireCorrection.v1"

    private init() {
        let savedMode = UserDefaults.standard.string(forKey: appearanceKey)
        self.appearanceMode = AppearanceMode(rawValue: savedMode ?? "") ?? .dark
        let savedTire = UserDefaults.standard.string(forKey: rearTireKey)
        self.rearTireSpec = RearTireSpec(rawValue: savedTire ?? "") ?? .stock90_90_10
        self.tireCorrectionEnabled = UserDefaults.standard.bool(forKey: tireCorrKey)
        self.isLoggedIn = api.isLoggedIn
        self.selectedVin = UserDefaults.standard.string(forKey: selectedVinKey)
        self.customVehicleImageData = Self.loadVehicleImageData()
    }

    /// 行程与速度修正倍率（如后轮改装 100/90-10 时为 1.068）
    var mileageCorrectionFactor: Double {
        tireCorrectionEnabled ? rearTireSpec.factor : 1.0
    }

    func corrected(_ rawValue: Double) -> Double {
        rawValue * mileageCorrectionFactor
    }

    func saveCustomVehicleImage(_ data: Data?) {
        customVehicleImageData = data
        guard let url = Self.vehicleImageFileURL() else { return }
        if let data {
            try? data.write(to: url, options: [.atomic])
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func vehicleImageFileURL() -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("custom_vehicle_hero.jpg")
    }

    private static func loadVehicleImageData() -> Data? {
        guard let url = vehicleImageFileURL() else { return nil }
        return try? Data(contentsOf: url)
    }

    var selectedVehicle: Vehicle? {
        if let vin = selectedVin, let found = vehicles.first(where: { $0.vinNo.caseInsensitiveCompare(vin) == .orderedSame }) {
            return found
        }
        return vehicles.first
    }

    var estimatedChargeRemainMinutes: Int? {
        guard let v = selectedVehicle, v.isCharging else { return nil }
        if let serverMins = v.expectFullMinutes, serverMins > 0 { return serverMins }
        return ChargeLedgerStore.shared.batterySpec.estimateFullMinutes(currentSoc: v.soc, livePowerW: v.powerW)
    }

    // MARK: - 启动与全量刷新

    func bootstrap() async {
        guard isLoggedIn else { return }
        await refreshVehicleData()
        await refreshPoints()
        await refreshRides()
    }

    func refreshVehicleData() async {
        guard isLoggedIn else { return }
        isLoadingVehicle = true
        errorMessage = nil
        defer { isLoadingVehicle = false }

        do {
            var list = try await api.fetchVehicles()
            if selectedVin == nil || !list.contains(where: { $0.vinNo == selectedVin }) {
                selectedVin = list.first?.vinNo
            }
            if let vin = selectedVin ?? list.first?.vinNo {
                async let detailTask = try? api.fetchVehicleDetail(vin: vin)
                async let batteryTask = try? api.fetchBatteryInfo(vin: vin)
                let (detail, bat) = await (detailTask, batteryTask)

                if let idx = list.firstIndex(where: { $0.vinNo == vin }) {
                    if let detail {
                        list[idx] = list[idx].merged(with: detail)
                    }
                    if let bat {
                        batteryStatus = bat
                        if let soc = bat.soc { list[idx].soc = soc }
                        if let v = bat.voltage { list[idx].voltage = v }
                        if let c = bat.current { list[idx].current = c }
                        if let p = bat.powerW { list[idx].powerW = p }
                        if let t = bat.tempC { list[idx].batteryTempC = t }
                        if let chg = bat.isCharging { list[idx].isCharging = chg }
                        if let r = bat.rangeKm, r > 0 { list[idx].rangeKm = r }
                    }
                    let tire = await api.fetchTireStatus(vin: vin, builtIn: list[idx].builtInTirePressure)
                    if let tire { tireStatus = tire }
                }
            }
            vehicles = list
            lastUpdatedAt = Date()

            if let v = selectedVehicle {
                ChargeLedgerStore.shared.recordAutomaticSnapshot(vehicle: v)
                BLEVehicleManager.shared.updateVehicleCredentials(vehicle: v)
                syncSharedSnapshotAndLiveActivity()
            }
        } catch ZeehoAPIError.unauthorized {
            logout()
            errorMessage = "登录已失效，请重新登录"
        } catch {
            errorMessage = error.localizedDescription
            DiagnosticsStore.log("APP", "刷新车况失败：\(error.localizedDescription)", level: .error)
        }
    }

    func selectVehicle(vin: String) {
        guard selectedVin != vin else { return }
        selectedVin = vin
        batteryStatus = nil
        tireStatus = nil
        vehicleSettingsRaw = [:]
        Task {
            await refreshVehicleData()
            await refreshRides()
        }
    }

    // MARK: - 4G 远程控车

    func executeControl(_ action: ZeehoAPIClient.RemoteControlAction, label: String) async {
        guard let vin = selectedVehicle?.vinNo else {
            showToast("当前未绑定车辆")
            return
        }
        busyControlLabel = label
        defer { busyControlLabel = nil }

        do {
            let msg = try await api.sendRemoteControl(vin: vin, action: action)
            // 乐观更新锁状态
            if action == .unlock || action == .lock,
               let idx = vehicles.firstIndex(where: { $0.vinNo == vin }) {
                vehicles[idx].isLocked = (action == .lock)
                syncSharedSnapshotAndLiveActivity()
            }
            showToast(msg)
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self.refreshVehicleData()
            }
        } catch {
            showToast("操作失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 车辆设置

    func loadVehicleSettings() async {
        guard let vin = selectedVehicle?.vinNo else { return }
        isLoadingSettings = true
        defer { isLoadingSettings = false }
        do {
            vehicleSettingsRaw = try await api.fetchVehicleSettings(vin: vin)
        } catch {
            showToast("读取车辆设置失败：\(error.localizedDescription)")
        }
    }

    func settingValue(for item: VehicleSettingItem) -> String {
        let keys = item.readKeys.isEmpty ? [item.key] : item.readKeys
        for key in keys {
            if let raw = lookupSettingValue(path: key) {
                if let b = raw as? Bool { return b ? "1" : "0" }
                if let s = JSONValue.string(raw) {
                    if s.lowercased() == "true" { return "1" }
                    if s.lowercased() == "false" { return "0" }
                    return s
                }
            }
        }
        return ""
    }

    private func lookupSettingValue(path: String) -> Any? {
        if path.contains(".") {
            let parts = path.split(separator: ".").map(String.init)
            guard parts.count == 2, let nested = vehicleSettingsRaw[parts[0]] as? [String: Any] else { return nil }
            return nested[parts[1]]
        }
        return vehicleSettingsRaw[path]
    }

    func updateSetting(item: VehicleSettingItem, value: String) async {
        guard let vin = selectedVehicle?.vinNo, busySettingKey == nil else { return }
        busySettingKey = item.key
        defer { busySettingKey = nil }
        do {
            try await api.updateVehicleSetting(vin: vin, item: item, value: value)
            let key = item.readKeys.first ?? item.key
            if key.contains(".") {
                let parts = key.split(separator: ".").map(String.init)
                if parts.count == 2 {
                    var nested = vehicleSettingsRaw[parts[0]] as? [String: Any] ?? [:]
                    nested[parts[1]] = value
                    vehicleSettingsRaw[parts[0]] = nested
                }
            } else {
                vehicleSettingsRaw[key] = value
            }
            showToast("\(item.title)已更新")
        } catch {
            showToast("\(item.title)修改失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 签到与积分（合法个人接口）

    func refreshPoints() async {
        guard isLoggedIn else { return }
        isLoadingPoints = true
        defer { isLoadingPoints = false }
        do {
            pointsDashboard = try await api.fetchPointsDashboard()
            syncSharedSnapshotAndLiveActivity()
        } catch {
            DiagnosticsStore.log("SIGN", "刷新积分失败：\(error.localizedDescription)", level: .warn)
        }
    }

    func signInToday() async {
        isLoadingPoints = true
        defer { isLoadingPoints = false }
        do {
            let msg = try await api.performDailySignIn()
            showToast(msg)
            await refreshPoints()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func openBlindBox() async {
        isLoadingPoints = true
        defer { isLoadingPoints = false }
        do {
            let msg = try await api.openSignInBlindBox()
            showToast(msg)
            await refreshPoints()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    // MARK: - 骑行记录

    func refreshRides() async {
        guard isLoggedIn, let vin = selectedVehicle?.vinNo else { return }
        isLoadingRides = true
        defer { isLoadingRides = false }

        async let summaryTask = api.fetchRideSummary(vin: vin, monthDate: selectedRideMonth)
        async let tracksTask = try? api.fetchRideTracks(vin: vin, monthDate: selectedRideMonth)
        let (summary, tracks) = await (summaryTask, tracksTask)
        rideSummary = summary
        if let tracks {
            rideTracks = tracks
        }
        syncSharedSnapshotAndLiveActivity()
    }

    func shiftRideMonth(by delta: Int) {
        guard let next = Calendar.current.date(byAdding: .month, value: delta, to: selectedRideMonth) else { return }
        if next > Date() { return }
        selectedRideMonth = next
        Task { await refreshRides() }
    }

    // MARK: - 会话 & 小组件/灵动岛同步

    func onLoginSucceeded() async {
        isLoggedIn = true
        await bootstrap()
    }

    func logout() {
        api.clearSession()
        isLoggedIn = false
        vehicles = []
        selectedVin = nil
        batteryStatus = nil
        tireStatus = nil
        vehicleSettingsRaw = [:]
        pointsDashboard = PointsDashboard()
        rideSummary = RideSummaryStats()
        rideTracks = []
        BLEVehicleManager.shared.disconnect()
        Task { await ChargeLiveActivityManager.shared.endAll() }
    }

    func syncSharedSnapshotAndLiveActivity() {
        guard let v = selectedVehicle else { return }
        let snap = VehicleSnapshot(
            updatedAt: Date(),
            vin: v.vinNo,
            vehicleName: v.name,
            vehicleModel: v.modelName,
            soc: v.soc,
            rangeKm: v.rangeKm,
            voltage: v.voltage,
            current: v.current,
            powerW: v.powerW,
            batteryTempC: v.batteryTempC,
            isOnline: v.isOnline,
            isCharging: v.isCharging,
            chargeProgressPercent: v.chargeProgressPercent,
            chargeRemainMinutes: estimatedChargeRemainMinutes,
            isLocked: v.isLocked,
            isSeatClosed: v.isSeatClosed,
            totalMileageKm: v.totalMileageKm,
            todayMileageKm: rideSummary.todayMileageKm,
            frontTireBar: tireStatus?.frontBar,
            frontTireTempC: tireStatus?.frontTempC,
            rearTireBar: tireStatus?.rearBar,
            rearTireTempC: tireStatus?.rearTempC,
            address: v.address,
            signedToday: pointsDashboard.signIn.signedToday,
            continueDays: pointsDashboard.signIn.continueDays,
            totalIntegral: pointsDashboard.totalPoints
        )
        SharedSnapshotStore.save(snap)
        WidgetCenter.shared.reloadAllTimelines()

        Task {
            await ChargeLiveActivityManager.shared.sync(
                with: v,
                estimatedRemainMinutes: estimatedChargeRemainMinutes,
                forceStart: false
            )
        }
    }

    func toggleLiveActivityPin() async {
        guard let v = selectedVehicle else { return }
        if ChargeLiveActivityManager.shared.isRunning {
            await ChargeLiveActivityManager.shared.endAll(finalSoc: v.soc, rangeKm: v.rangeKm)
            showToast("已关闭灵动岛实时活动")
        } else {
            await ChargeLiveActivityManager.shared.sync(
                with: v,
                estimatedRemainMinutes: estimatedChargeRemainMinutes,
                forceStart: true
            )
            showToast(ChargeLiveActivityManager.shared.lastStatus)
        }
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            if self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
    }
}
