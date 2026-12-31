import AppIntents
import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

/// Tab 3：设置与车机互联总控页（聚合车机互联、电池 BMS/台账、仪表壁纸/主题/音效、胎压曲线、OTA、小组件灵动岛、每日签到任务、多账号与诊断日志）
struct SettingsTabView: View {
    @EnvironmentObject private var appState: NativeAppState
    @Binding var path: [NativeRoute]

    var body: some View {
        List {
            Section {
                NavigationLink(value: NativeRoute.garageAndAccounts) {
                    accountSummaryContent
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: appState.appearanceMode == .dark ? "moon.fill" : (appState.appearanceMode == .light ? "sun.max.fill" : "circle.lefthalf.filled"))
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Color.indigo, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("外观模式")
                                .font(.body)
                                .foregroundStyle(Color.primary)
                            Text("除蓝牙孪生仪表固定深色外，其余界面与小组件同步切换")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                    }

                    // 纯 SwiftUI 零掉帧外观模式三段胶囊按钮（规避 iOS 26/27 UISegmentedControl 切换深浅色时文字重影与掉帧）
                    HStack(spacing: 4) {
                        ForEach(AppAppearanceMode.allCases) { mode in
                            let selected = appState.appearanceMode == mode
                            Button {
                                guard !selected else { return }
                                AppleHaptics.selection()
                                appState.appearanceMode = mode
                            } label: {
                                Text(mode.shortTitle)
                                    .font(.subheadline.weight(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .background(
                                        Group {
                                            if selected {
                                                Capsule(style: .continuous)
                                                    .fill(Color(.systemBackground))
                                                    .shadow(color: Color.black.opacity(0.08), radius: 3, y: 1)
                                            }
                                        }
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color(.tertiarySystemFill), in: Capsule(style: .continuous))
                }
                .padding(.vertical, 4)
            } header: {
                Text("外观与深色模式")
            }

            Section("每日签到与积分") {
                settingsNavRow("每日签到、积分任务与成长等级", subtitle: "一键完成签到/分享/点赞/发帖 · 积分流水与盲盒", icon: "gift.fill", tint: .orange, route: .pointsAndSignIn)
            }

            Section("车机互联与蓝牙硬件") {
                settingsNavRow("投屏", subtitle: "CarPlay · 手机镜像统一入口与热点连接", icon: "airplayvideo", tint: .blue, route: .unifiedProjection)
                SettingsCarPlayNavRow()
                SettingsProjectionQualityNavRow()
                settingsNavRow("离屏地图投屏导航", subtitle: "高帧率地图与锁屏后台持续推流", icon: "map.fill", tint: .teal, route: .offscreenNavCast)
                SettingsNavLandscapeToggleRow()
                settingsNavRow("蓝牙孪生仪表", subtitle: "实时功率 · 极光 HUD · GPS 真实车速", icon: "gauge.with.dots.needle.67percent", tint: .purple, route: .bluetoothGauge)
                settingsNavRow("感应解锁 3.0 双蓝牙向导", subtitle: "ZEEHOK1 + ZEEHOK2 系统级 HID 配对", icon: "wave.3.forward.circle.fill", tint: .green, route: .inductiveUnlock3)
                SettingsBmsNavRow()
            }

            Section("电池、胎压与仪表个性化") {
                settingsNavRow("电池参数与续航自学习", subtitle: "额定能量 kWh 与充电时间校准", icon: "slider.horizontal.below.square.and.square.filled", tint: .orange, route: .batteryParameters)
                settingsNavRow("电池充放电历史与趋势曲线", subtitle: "31 天台账 · 充电记录 · 电压/温度/SOC 曲线", icon: "chart.xyaxis.line", tint: .green, route: .batteryHistory)
                settingsNavRow("胎压曲线与云端报警阈值", subtitle: "24h / 7d 胎压胎温走势与安全区间设置", icon: "tirepressure", tint: .cyan, route: .tireDetail)
                settingsNavRow("AE3 Pro 3D 车模与涂装", subtitle: "影棚级 3D 渲染、车灯座垫联动与改色", icon: "cube.transparent.fill", tint: .pink, route: .artworkSettings)
                settingsNavRow("仪表壁纸库与上传", subtitle: "相册裁切上传云端 · 一键下发车机仪表", icon: "photo.on.rectangle.angled", tint: .purple, route: .meterWallpapers)
                settingsNavRow("仪表主题商城", subtitle: "浏览车机仪表主题与一键应用下发", icon: "paintbrush.pointed.fill", tint: .indigo, route: .meterThemes)
                settingsNavRow("自定义音效（4 槽位 / 市场 / BLE2）", subtitle: "云端槽位绑定、上传删除、试听与 BLE2 传输", icon: "music.quarternote.3", tint: .red, route: .audioMarket)
                settingsNavRow("车机 OTA 固件与升级记录", subtitle: "版本检查、更新说明与历史 OTA 记录", icon: "arrow.down.circle.fill", tint: .teal, route: .otaInfo)
            }

            Section("系统能力与诊断") {
                settingsNavRow("小组件、灵动岛与 Apple Watch", subtitle: "手表快捷指令控车 · 智能叠放电量 · 灵动岛", icon: "applewatch.radiowaves.left.and.right", tint: .blue, route: .systemSurfaces)
                settingsNavRow("车辆消息通知中心", subtitle: "多分类消息 · 单条已读与滑动删除", icon: "bell.badge.fill", tint: .yellow, route: .messages)
                settingsNavRow("多账号与车库管理", subtitle: "切换账号、改车牌、4G 服务到期与绑车", icon: "person.2.badge.key.fill", tint: .cyan, route: .garageAndAccounts)
                settingsNavRow("诊断日志查看与导出", subtitle: "一键导出完整运行、控车与蓝牙/投屏日志", icon: "doc.text.magnifyingglass", tint: .gray, route: .diagnosticsLog)
            }
        }
        .listStyle(.insetGrouped)
        .appleScrollEdgeHaptics()
        .navigationTitle("设置")
        .toolbarColorScheme(appState.appearanceMode.colorScheme, for: .navigationBar)
        .toolbarBackground(.automatic, for: .navigationBar)
    }

    private var accountSummaryContent: some View {
        HStack(spacing: 14) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(appState.activeAccount?.displayTitle ?? "极核车主")
                    .font(.headline)
                    .foregroundStyle(Color.primary)
                Text("已聚合 \(appState.accountSnapshot.accounts.count) 个账号 · \(appState.vehicles.count) 台车辆 · 当前 \(appState.selectedVehicle?.name ?? "—")")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                if !appState.vehicleServiceStatus.endDateText.isEmpty {
                    let daysText = appState.vehicleServiceStatus.daysLeft.map { "（剩余 \($0) 天）" } ?? ""
                    Text("4G 车联网服务至 \(appState.vehicleServiceStatus.endDateText)\(daysText)")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func settingsNavRow(_ title: String, subtitle: String, icon: String, tint: Color, route: NativeRoute) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(tint, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body).foregroundStyle(Color.primary)
                    Text(subtitle).font(.caption2).foregroundStyle(Color.secondary).lineLimit(1)
                }
            }
            .padding(.vertical, 2)
        }
    }
}

/// 将蓝牙 BMS 实时连接状态隔离为独立极小行视图，避免 2.2s BMS 心跳触发整页 20 行设置列表重绘掉帧
private struct SettingsBmsNavRow: View {
    @ObservedObject private var bmsManager = ExternalBmsManager.shared

    var body: some View {
        NavigationLink(value: NativeRoute.bmsDetail) {
            HStack(spacing: 12) {
                Image(systemName: "bolt.batteryblock.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.mint, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("蓝牙电池 BMS").font(.body).foregroundStyle(Color.primary)
                    Text(bmsManager.isConnected ? "已连接 \(bmsManager.connectedDeviceName ?? "保护板")" : "20S 单体压差监控与容量自动同步")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 2)
        }
    }
}

private struct SettingsCarPlayNavRow: View {
    @ObservedObject private var settings = ProjectionSettingsStore.shared

    var body: some View {
        NavigationLink(value: NativeRoute.carPlaySettings) {
            HStack(spacing: 12) {
                Image(systemName: "car.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.indigo, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("CarPlay 设置").font(.body).foregroundStyle(Color.primary)
                    Text("自动投屏 · AE3 Pro 车把按键 · 画面缓冲自适应")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(settings.adaptiveBufferEnabled ? "自适应 \(settings.adaptedBufferDepth)帧" : "\(settings.adaptedBufferDepth)帧")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }
            .padding(.vertical, 2)
        }
    }
}

private struct SettingsProjectionQualityNavRow: View {
    @ObservedObject private var settings = ProjectionSettingsStore.shared

    var body: some View {
        NavigationLink(value: NativeRoute.projectionQuality) {
            HStack(spacing: 12) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.cyan, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("画质").font(.body).foregroundStyle(Color.primary)
                    Text("投屏和导航共用这一档")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("\(settings.qualitySummaryText)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }
            .padding(.vertical, 2)
        }
    }
}

private struct SettingsNavLandscapeToggleRow: View {
    @ObservedObject private var settings = ProjectionSettingsStore.shared

    var body: some View {
        Toggle(isOn: $settings.navDefaultLandscape) {
            HStack(spacing: 12) {
                Image(systemName: "rectangle.portrait.rotate")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("导航默认横屏").font(.body).foregroundStyle(Color.primary)
                    Text("进入导航时优先切横屏仪表，页面内可随时切换")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 2)
        }
    }
}

// MARK: - 1. 桌面小组件、单实例灵动岛与后台定位保活设置页

struct SystemSurfacesSettingsView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var pickedWallpaper: PhotosPickerItem?
    @State private var isSyncingNow = false
    @State private var notifAuthStatus: UNAuthorizationStatus = .notDetermined

    var body: some View {
        Form {
            Section {
                Toggle("推送车辆信息到 iPhone 通知中心", isOn: Binding(
                    get: { appState.surfacePrefs.notificationsEnabled },
                    set: { newVal in
                        if newVal {
                            Task {
                                let granted = await VehicleNotificationBridge.shared.requestAuthorization()
                                notifAuthStatus = await VehicleNotificationBridge.shared.authorizationStatus()
                                if granted {
                                    appState.surfacePrefs.notificationsEnabled = true
                                    VehicleNotificationBridge.shared.scheduleBackgroundRefreshIfNeeded(prefs: appState.surfacePrefs)
                                    appState.showToast("已开启 iPhone 通知中心推送（自动同步至 Apple Watch）")
                                } else {
                                    appState.surfacePrefs.notificationsEnabled = false
                                    appState.showToast("系统未授权通知，请在 iPhone 设置 → 通知中允许极核面板")
                                }
                            }
                        } else {
                            appState.surfacePrefs.notificationsEnabled = false
                            VehicleNotificationBridge.shared.scheduleBackgroundRefreshIfNeeded(prefs: appState.surfacePrefs)
                        }
                    }
                ))

                if appState.surfacePrefs.notificationsEnabled {
                    Toggle("极核云端车辆消息与告警", isOn: $appState.surfacePrefs.notifyCloudMessages)
                    Toggle("充满电提醒（100% / 停止充电）", isOn: $appState.surfacePrefs.notifyChargeComplete)
                    Toggle("低电量提醒（低于设定阈值）", isOn: $appState.surfacePrefs.notifyLowBattery)
                    Toggle("车辆解锁 / 座垫被打开提醒", isOn: $appState.surfacePrefs.notifySecurityEvents)
                }

                HStack {
                    Text("系统通知权限")
                    Spacer()
                    Text(notifAuthLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(notifAuthStatus == .authorized || notifAuthStatus == .provisional ? .green : .orange)
                }

                if notifAuthStatus == .denied {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("前往 iPhone 系统设置开启通知权限", systemImage: "gear")
                    }
                } else {
                    Button {
                        AppleHaptics.light()
                        Task {
                            let granted = await VehicleNotificationBridge.shared.requestAuthorization()
                            notifAuthStatus = await VehicleNotificationBridge.shared.authorizationStatus()
                            if granted {
                                VehicleNotificationBridge.shared.sendTestNotification(vehicleName: appState.selectedVehicle?.name ?? "AE3 Pro")
                                appState.showToast("测试通知将在 2 秒内弹出")
                            } else {
                                appState.showToast("请先允许通知权限后再测试")
                            }
                        }
                    } label: {
                        Label("发送一条测试通知", systemImage: "bell.badge")
                    }
                }
            } header: {
                Text("iPhone 通知中心推送")
            } footer: {
                Text("由于独立签名包无法接收车企远程 APNs，极核面板通过 iOS 系统后台刷新（约 15~30 分钟）+ 下方「后台保活策略」（开启后可分钟级准实时刷新），自动拉取极核云端新消息及充满/低电/异动事件，并以系统横幅推送到 iPhone 通知中心（同时自动震动镜像到 Apple Watch）。")
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "applewatch.radiowaves.left.and.right")
                            .font(.title2)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("免手表证书 · 全能签直接可用")
                                .font(.subheadline.weight(.bold))
                            Text("已向 iOS / Apple Watch 自动注册 6 项后台直连控车与查电量指令，抬腕即可操作，无需亮屏打开手机 App。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    ShortcutsLink()
                        .shortcutsLinkStyle(.automatic)
                }
                .padding(.vertical, 4)

                watchShortcutRow("查看电量与续航", phrase: "用极核面板查电量 / 看续航", icon: "battery.100percent.bolt", tint: .green)
                watchShortcutRow("打开座垫（座桶）", phrase: "用极核面板开座垫 / 开座桶", icon: "archivebox.fill", tint: .indigo)
                watchShortcutRow("开关车锁（自动切换）", phrase: "用极核面板开关锁", icon: "lock.open.fill", tint: .blue)
                watchShortcutRow("远程开锁 / 远程关锁", phrase: "用极核面板开锁 / 关锁", icon: "key.fill", tint: .orange)
                watchShortcutRow("寻车鸣笛", phrase: "用极核面板寻车", icon: "speaker.wave.3.fill", tint: .teal)

                Button {
                    AppleHaptics.light()
                    guard !isSyncingNow else { return }
                    isSyncingNow = true
                    Task {
                        await appState.refreshCurrentVehicleDetail(silent: true)
                        appState.synchronizeWidgetsAndLiveActivity()
                        isSyncingNow = false
                        appState.showToast("已同步最新电量与续航至小组件和手表智能叠放")
                    }
                } label: {
                    HStack {
                        Label(isSyncingNow ? "正在同步车况…" : "立即同步到桌面与手表智能叠放", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if isSyncingNow {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            } header: {
                Text("Apple Watch 控车与电量续航")
            } footer: {
                Text("配置方法：① 点上方按钮在「快捷指令」App 中确认已出现「极核面板」指令；② 在 Apple Watch 表盘编辑里添加「快捷指令」组件并选「打开座垫」「开关车锁」或「查看电量与续航」（Ultra 可直接绑定操作按钮）；③ 开启下方灵动岛实时活动后，watchOS 智能叠放顶部将自动展示手表专属实时电量、续航、充电功率与车锁/座垫卡片。")
            }

            Section("桌面小组件与灵动岛实时活动") {
                Toggle("启用桌面小组件与灵动岛同步", isOn: $appState.surfacePrefs.enabled)
                Toggle("驻车/骑行灵动岛实时活动", isOn: $appState.surfacePrefs.liveVehicleActivity)
                    .disabled(!appState.surfacePrefs.enabled)
                Toggle("充电进度灵动岛实时活动", isOn: $appState.surfacePrefs.liveChargingActivity)
                    .disabled(!appState.surfacePrefs.enabled)
                Toggle("允许小组件后台独立刷新车况", isOn: $appState.surfacePrefs.independentRefreshEnabled)
                    .disabled(!appState.surfacePrefs.enabled)
                Stepper(
                    "低电量红字提醒值：\(appState.surfacePrefs.lowSocThreshold)%",
                    value: Binding(
                        get: { appState.surfacePrefs.lowSocThreshold },
                        set: { newVal in
                            AppleHaptics.selection()
                            UserDefaults.standard.set(true, forKey: "zeehocoui.native.user_low_soc_override.v1")
                            appState.surfacePrefs.lowSocThreshold = newVal
                        }
                    ),
                    in: 5...50,
                    step: 5
                )
                .disabled(!appState.surfacePrefs.enabled)
                Text("未充电时灵动岛左侧电量默认为绿色，低于该提醒值（同步读取车机「低电量告警阈值」）时自动切换红色；右侧续航固定蓝色。充电时左侧绿色电量、右侧蓝色功率 W。")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            Section("后台低功耗定位保活（充电持续采样）") {
                Picker("后台保活策略", selection: $appState.surfacePrefs.keepAliveMode) {
                    Text("关闭").tag("off")
                    Text("仅充电期间保活（推荐）").tag("charging")
                    Text("始终后台保活").tag("always")
                }
                Text("开启「仅充电期间保活」后，车辆充电时将自动维持后台采样以精确学习 85% 恒压段充电曲线并实时刷新灵动岛。")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            Section("首页自定义壁纸") {
                PhotosPicker(selection: $pickedWallpaper, matching: .images) {
                    Label("从相册选择首页毛玻璃背景图", systemImage: "photo.fill")
                }
                if !appState.homeWallpaperFilename.isEmpty {
                    Button("清除首页自定义背景", role: .destructive) {
                        appState.homeWallpaperFilename = ""
                        UserDefaults.standard.removeObject(forKey: "zeehocoui.native.home_wallpaper.v1")
                    }
                }
            }
        }
        .navigationTitle("小组件与 Watch")
        .task {
            notifAuthStatus = await VehicleNotificationBridge.shared.authorizationStatus()
        }
        .onChange(of: pickedWallpaper) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data),
                   let jpg = img.jpegData(compressionQuality: 0.85),
                   let dir = try? Vehicle3DAssetManager.customArtDirectory() {
                    let name = "wallpaper-\(Int(Date().timeIntervalSince1970)).jpg"
                    try? jpg.write(to: dir.appendingPathComponent(name), options: .atomic)
                    appState.homeWallpaperFilename = name
                    UserDefaults.standard.set(name, forKey: "zeehocoui.native.home_wallpaper.v1")
                    appState.showToast("首页背景已更新")
                }
            }
        }
    }

    private var notifAuthLabel: String {
        switch notifAuthStatus {
        case .authorized: return "已允许"
        case .provisional: return "临时允许"
        case .denied: return "已关闭"
        default: return "未申请"
        }
    }

    private func watchShortcutRow(_ title: String, phrase: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(tint, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text("Siri 口令：「\(phrase)」")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 2. 云端自定义音效（4 槽位 / 云端库上传删除）+ 音效市场 + BLE2 下发页

struct AudioMarketAndPushView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bleManager = ZeehoBleVehicleManager.shared

    enum AudioTab: String, CaseIterable, Identifiable {
        case cloud = "车机云端槽位"
        case market = "音效市场"
        var id: String { rawValue }
    }

    @State private var activeTab: AudioTab = .cloud
    @State private var cloudSlots: [CloudAudioActionSlot] = []
    @State private var cloudItems: [CloudAudioItem] = []
    @State private var isLoadingCloud = true

    @State private var marketItems: [AudioMarketItem] = []
    @State private var selectedCategory = "全部"
    @State private var searchText = ""
    @State private var playingId: String?
    @State private var player: AVPlayer?
    @State private var showCloudImporter = false
    @State private var showBleImporter = false
    @State private var isBusy = false

    private var categories: [String] {
        ["全部"] + Array(Set(marketItems.map(\.category))).sorted()
    }

    private var filteredMarket: [AudioMarketItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return marketItems.filter { item in
            let catOk = selectedCategory == "全部" || item.category == selectedCategory
            let qOk = q.isEmpty || item.title.lowercased().contains(q) || item.author.lowercased().contains(q)
            return catOk && qOk
        }
    }

    var body: some View {
        List {
            Section {
                Picker("模式", selection: $activeTab) {
                    ForEach(AudioTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if let prog = bleManager.audioTransferProgress {
                Section("正在通过 BLE2 向仪表传输音效") {
                    ProgressView(value: prog)
                    Text("已完成 \(Int((prog * 100).rounded()))%，请保持仪表常亮…")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }

            if activeTab == .cloud {
                cloudSectionViews
            } else {
                marketSectionViews
            }
        }
        .navigationTitle("自定义音效")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            await loadBundledMarketAsync()
            await reloadCloudAudio()
        }
        .refreshable { await reloadCloudAudio() }
        .onDisappear {
            player?.pause()
            playingId = nil
        }
        .fileImporter(isPresented: $showCloudImporter, allowedContentTypes: [.mp3, .audio], allowsMultipleSelection: false) { res in
            handleLocalFileUploadToCloud(res)
        }
        .fileImporter(isPresented: $showBleImporter, allowedContentTypes: [.mp3, .audio], allowsMultipleSelection: false) { res in
            handleLocalFileBlePush(res)
        }
    }

    @ViewBuilder
    private var cloudSectionViews: some View {
        Section {
            Button {
                showCloudImporter = true
            } label: {
                Label("从「文件」上传 MP3 至车机云端库（≤200 KB）", systemImage: "icloud.and.arrow.up")
            }
            .disabled(isBusy)

            Button {
                showBleImporter = true
            } label: {
                Label("通过蓝牙 BLE2 直接发送本地 MP3 至仪表", systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(isBusy)
        }

        Section("车机 4 槽位音效绑定（commond 101）") {
            if isLoadingCloud && cloudSlots.isEmpty {
                ProgressView("正在读取车机音效槽位…")
            } else if cloudSlots.isEmpty {
                Text("当前车辆未返回云端槽位列表，下拉可刷新。")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            } else {
                ForEach(cloudSlots) { slot in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(slot.name).font(.subheadline.weight(.semibold))
                            Text("当前：\(slot.currentAudioName)")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        if !cloudItems.isEmpty {
                            Menu("更换") {
                                ForEach(cloudItems) { audio in
                                    Button(audio.name) {
                                        bindAudio(audio, toSlot: slot.code)
                                    }
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .disabled(isBusy)
                        }
                    }
                }
            }
        }

        Section("我的云端自定义音效（\(cloudItems.count) 首）") {
            if cloudItems.isEmpty {
                Text("暂无云端自定义音效，可上传本地 MP3 或在「音效市场」一键上传到车机库。")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            } else {
                ForEach(cloudItems) { audio in
                    HStack(spacing: 10) {
                        if !audio.audioUrl.isEmpty {
                            Button {
                                togglePreviewUrl(id: "cloud-\(audio.id)", rawUrl: audio.audioUrl)
                            } label: {
                                Image(systemName: playingId == "cloud-\(audio.id)" ? "stop.circle.fill" : "play.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(audio.name).font(.subheadline.weight(.medium))
                            Text("编号 #\(audio.nr)")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            deleteCloudAudio(audio)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var marketSectionViews: some View {
        Section {
            TextField("搜索粤语 / 机甲 / 热门音效…", text: $searchText)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(categories, id: \.self) { cat in
                        Button {
                            selectedCategory = cat
                        } label: {
                            Text(cat)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(selectedCategory == cat ? Color.accentColor : Color(.tertiarySystemFill), in: Capsule())
                                .foregroundStyle(selectedCategory == cat ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
        }

        Section("精选音效市场（共 \(filteredMarket.count) 首）") {
            ForEach(filteredMarket) { item in
                HStack(spacing: 10) {
                    Button {
                        togglePreviewUrl(id: item.id, rawUrl: item.url)
                    } label: {
                        Image(systemName: playingId == item.id ? "stop.circle.fill" : "play.circle.fill")
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.subheadline.weight(.semibold))
                        Text("\(item.category) · \(item.author) · \(item.durationText)")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()

                    Menu("使用") {
                        Button("上传到车机云端库") {
                            downloadAndUploadCloud(item)
                        }
                        Button("通过 BLE2 直接发往仪表") {
                            downloadAndPushBle(item)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
        }
    }

    private func reloadCloudAudio() async {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else {
            isLoadingCloud = false
            return
        }
        isLoadingCloud = true
        let (slots, items) = await ZeehoCloudClient.shared.fetchCloudCustomAudio(vin: v.vinNo, token: acc.token, userId: acc.userId)
        cloudSlots = slots
        cloudItems = items
        isLoadingCloud = false
    }

    private func bindAudio(_ audio: CloudAudioItem, toSlot code: Int) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isBusy = true
        Task {
            do {
                try await ZeehoCloudClient.shared.bindCloudAudioSlot(vin: v.vinNo, slotCode: code, nr: audio.nr, token: acc.token, userId: acc.userId)
                await reloadCloudAudio()
                appState.showToast("已将「\(audio.name)」绑定到槽位 \(code)")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }

    private func deleteCloudAudio(_ audio: CloudAudioItem) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isBusy = true
        Task {
            do {
                try await ZeehoCloudClient.shared.deleteCloudCustomAudio(vin: v.vinNo, audioId: audio.id, token: acc.token, userId: acc.userId)
                await reloadCloudAudio()
                appState.showToast("已删除云端音效「\(audio.name)」")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }

    private func handleLocalFileUploadToCloud(_ res: Result<[URL], Error>) {
        guard case .success(let urls) = res, let url = urls.first,
              let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return }
        let baseName = url.deletingPathExtension().lastPathComponent
        isBusy = true
        Task {
            do {
                try await ZeehoCloudClient.shared.uploadCloudCustomAudio(vin: v.vinNo, name: baseName, audioData: data, token: acc.token)
                await reloadCloudAudio()
                appState.showToast("「\(baseName)」已上传到车机云端音效库")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }

    private func handleLocalFileBlePush(_ res: Result<[URL], Error>) {
        guard case .success(let urls) = res, let url = urls.first, let v = appState.selectedVehicle else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return }
        isBusy = true
        Task {
            do {
                try await bleManager.pushCustomAudioMp3Data(data, to: v)
                appState.showToast("音效已通过 BLE2 发送至车机仪表")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }

    private func loadBundledMarketAsync() async {
        guard marketItems.isEmpty else { return }
        let loaded = await Task.detached(priority: .userInitiated) { () -> [AudioMarketItem] in
            let candidates: [URL?] = [
                Bundle.main.url(forResource: "coui_audio_market", withExtension: "json"),
                Bundle.main.resourceURL?.appendingPathComponent("Resources/coui_audio_market.json"),
            ]
            guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
                  let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = root["items"] as? [[String: Any]] else { return [] }
            return arr.compactMap { row in
                guard let id = JSONValue.string(row["id"]),
                      let name = JSONValue.string(row["name"]),
                      let link = JSONValue.string(row["url"]) else { return nil }
                let cat = JSONValue.string(row["category"]) ?? "精选"
                let author = JSONValue.string(row["author"]) ?? "极核社区"
                let ms = JSONValue.int(row["duration_ms"]) ?? 0
                return AudioMarketItem(id: id, title: name, category: cat, author: author, url: link, durationText: "\(max(1, ms / 1000))s")
            }
        }.value
        marketItems = loaded
    }

    private func togglePreviewUrl(id: String, rawUrl: String) {
        if playingId == id {
            player?.pause()
            playingId = nil
            return
        }
        guard let url = URL(string: rawUrl) else { return }
        player = AVPlayer(url: url)
        player?.play()
        playingId = id
    }

    private func downloadAndUploadCloud(_ item: AudioMarketItem) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount,
              let url = URL(string: item.url) else { return }
        isBusy = true
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                try await ZeehoCloudClient.shared.uploadCloudCustomAudio(vin: v.vinNo, name: item.title, audioData: data, token: acc.token)
                await reloadCloudAudio()
                activeTab = .cloud
                appState.showToast("「\(item.title)」已上传到云端音效库")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }

    private func downloadAndPushBle(_ item: AudioMarketItem) {
        guard let v = appState.selectedVehicle, let url = URL(string: item.url) else { return }
        isBusy = true
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                try await bleManager.pushCustomAudioMp3Data(data, to: v)
                appState.showToast("「\(item.title)」已通过 BLE2 传输至仪表")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }
}

// MARK: - 3. 完整 OTA 固件版本检查与历史升级记录页

struct OtaFirmwareInfoView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var info = OtaVersionInfo()
    @State private var isLoading = true

    var body: some View {
        List {
            if isLoading {
                ProgressView("正在检查车机固件版本与历史记录…")
            } else {
                if info.hasUpdate || !info.availablePackages.isEmpty {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: "icloud.and.arrow.down.fill")
                                .font(.title2)
                                .foregroundStyle(.blue)
                                .frame(width: 40, height: 40)
                                .background(Color.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                Text("发现 \(max(1, info.availablePackages.count)) 个新固件")
                                    .font(.headline)
                                    .foregroundStyle(Color.primary)
                                Text(info.availablePackages.first?.title ?? info.targetVersion ?? "检测到可升级固件，请在车辆通电后前往仪表确认刷写")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !info.availablePackages.isEmpty {
                    Section("待升级 / 可用固件列表（\(info.availablePackages.count) 项）") {
                        ForEach(info.availablePackages) { pkg in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(pkg.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.primary)
                                    Spacer()
                                    Text(pkg.sourceLabel)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.14), in: Capsule())
                                        .foregroundStyle(.blue)
                                }
                                HStack(spacing: 10) {
                                    if !pkg.version.isEmpty {
                                        Text("版本：\(pkg.version)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(Color.secondary)
                                    }
                                    if let bytes = pkg.sizeBytes, bytes > 0 {
                                        Text(String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0)))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(Color.secondary)
                                    }
                                }
                                if !pkg.notes.isEmpty {
                                    Text(pkg.notes)
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(4)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                Section("当前车机固件") {
                    LabeledContent("当前版本", value: info.currentVersion)
                    if let target = info.targetVersion, !target.isEmpty {
                        LabeledContent("最新可用版本", value: target)
                    }
                    LabeledContent("检测结果", value: info.hasUpdate ? "发现新固件（请在车辆仪表确认更新）" : "已是最新稳定版本")
                    if !info.updatedAtText.isEmpty {
                        LabeledContent("发布时间", value: info.updatedAtText)
                    }
                }
                if !info.releaseNotes.isEmpty {
                    Section("更新日志说明") {
                        Text(info.releaseNotes).font(.footnote).foregroundStyle(Color.secondary)
                    }
                }
                Section("历史 OTA 升级记录（\(info.records.count) 条）") {
                    if info.records.isEmpty {
                        Text("暂无历史 OTA 升级记录").font(.footnote).foregroundStyle(Color.secondary)
                    } else {
                        ForEach(info.records) { rec in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(rec.version).font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text(rec.statusText)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                                if !rec.timeText.isEmpty {
                                    Text(rec.timeText).font(.caption2).foregroundStyle(Color.secondary)
                                }
                                if !rec.notes.isEmpty {
                                    Text(rec.notes).font(.caption).foregroundStyle(Color.secondary).lineLimit(3)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
        .navigationTitle("OTA 固件版本")
        .task { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else {
            isLoading = false
            return
        }
        isLoading = true
        info = await ZeehoCloudClient.shared.fetchOtaInfo(vin: v.vinNo, token: acc.token, userId: acc.userId)
        isLoading = false
    }
}

// MARK: - 4. 每日签到、一键全部任务（签到+分享+点赞+发帖）、单任务执行、连签盲盒与近期积分流水页

struct PointsAndSignInView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var isBusy = false
    @State private var activeActionText = ""
    @State private var postContent = "今日骑行打卡，安全出行！"
    @State private var autoDeletePost = true
    @State private var actionLogs: [String] = []

    private var board: PointsDashboard { appState.pointsDashboard }

    private func isTaskDone(_ code: String) -> Bool {
        board.tasks.first(where: { $0.code == code })?.isDone == true
    }

    var body: some View {
        let signDone = board.signIn.signedToday
        let likeDone = isTaskDone("1026")
        let shareDone = isTaskDone("1024")
        let postDone = isTaskDone("1023")
        let allActiveDone = signDone && likeDone && shareDone && postDone

        List {
            // 1. 积分总览 + 一键全部完成 + 4 个独立任务按键 + 盲盒
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("当前可用积分").font(.caption).foregroundStyle(Color.secondary)
                            Text("\(board.totalPoints)")
                                .font(.system(size: 38, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.accentColor)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            Text("本月已签 \(board.signIn.signCount) 天")
                                .font(.subheadline.weight(.semibold))
                            if let totalCnt = board.signIn.totalSignCount ?? (board.signIn.continueDays > 0 ? board.signIn.continueDays : nil) {
                                Text("连签进度 \(totalCnt) 天（满 30 天开盲盒）")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            if !board.growthLevelName.isEmpty || board.badgeTotalCount > 0 {
                                Text("\(board.growthLevelName.isEmpty ? "成长" : board.growthLevelName) · 勋章 \(board.badgeAcquiredCount)/\(board.badgeTotalCount)")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }

                    // 一键全自动完成（签到 + 点赞 + 分享 + 发帖）
                    Button {
                        performAllDailyTasks()
                    } label: {
                        HStack(spacing: 8) {
                            if isBusy && !activeActionText.isEmpty {
                                ProgressView().controlSize(.small).tint(.white)
                                Text(activeActionText)
                                    .font(.subheadline.weight(.semibold))
                            } else {
                                Image(systemName: allActiveDone ? "checkmark.seal.fill" : "sparkles")
                                Text(allActiveDone ? "今日签到与社区任务已全部完成 ✓" : "一键完成全部任务（签到 + 分享 + 点赞 + 发帖）")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isBusy)

                    // 4 个独立任务按键 + 盲盒
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        singleTaskActionButton(
                            title: signDone ? "今日已签到" : "每日签到",
                            icon: "checkmark.seal.fill",
                            done: signDone,
                            tint: .blue
                        ) {
                            performSignIn()
                        }

                        singleTaskActionButton(
                            title: shareDone ? "分享已完成" : "分享领分",
                            icon: "square.and.arrow.up",
                            done: shareDone,
                            tint: .cyan
                        ) {
                            performShareTask()
                        }

                        singleTaskActionButton(
                            title: likeDone ? "点赞已完成" : "点赞领分",
                            icon: "hand.thumbsup.fill",
                            done: likeDone,
                            tint: .orange
                        ) {
                            performLikeTask()
                        }

                        singleTaskActionButton(
                            title: postDone ? "发帖已完成" : "发帖领分",
                            icon: "square.and.pencil",
                            done: postDone,
                            tint: .purple
                        ) {
                            performPostTask()
                        }
                    }

                    Button {
                        openBlindBox()
                    } label: {
                        Label("开启 30 天连签盲盒", systemImage: "gift.fill")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
                .padding(.vertical, 6)
            }

            // 2. 发帖打卡选项
            Section("发帖任务选项（code 1023）") {
                TextField("发帖打卡内容", text: $postContent)
                    .font(.subheadline)
                Toggle("发帖领分后自动删除打卡帖（推荐）", isOn: $autoDeletePost)
                    .font(.subheadline)
            }

            // 3. 实时执行日志
            if !actionLogs.isEmpty {
                Section("任务执行记录") {
                    ForEach(Array(actionLogs.suffix(8).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption.monospaced())
                            .foregroundStyle(Color.primary)
                    }
                }
            }

            // 4. 本月签到日历
            if !board.signIn.days.isEmpty {
                Section("本月签到日历") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 6) {
                        ForEach(board.signIn.days) { day in
                            let dayNum = String(day.date.suffix(2))
                            VStack(spacing: 2) {
                                Text(dayNum)
                                    .font(.caption2.bold().monospacedDigit())
                                    .foregroundStyle(day.isSigned ? Color.white : Color.primary)
                                if day.score > 0 {
                                    Text("+\(day.score)")
                                        .font(.system(size: 8))
                                        .foregroundStyle(day.isSigned ? Color.white.opacity(0.9) : Color.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(day.isSigned ? Color.green : Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            // 5. 每日积分任务列表（每项可操作任务支持单独点击完成）
            if !board.tasks.isEmpty {
                Section("每日积分任务（\(board.tasks.filter(\.isDone).count)/\(board.tasks.count)）") {
                    ForEach(board.tasks) { task in
                        HStack(spacing: 10) {
                            Image(systemName: task.isDone ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(task.isDone ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(task.name).font(.subheadline.weight(.medium))
                                if !task.remarks.isEmpty {
                                    Text(task.remarks).font(.caption2).foregroundStyle(Color.secondary)
                                }
                            }
                            Spacer()
                            Text("+\(task.pointsText)")
                                .font(.caption.bold())
                                .foregroundStyle(task.isDone ? Color.secondary : Color.orange)

                            if task.isActionable && !task.isDone {
                                Button("完成") {
                                    triggerTaskByCode(task.code)
                                }
                                .font(.caption2.weight(.semibold))
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                .disabled(isBusy)
                            }
                        }
                    }
                }
            }

            // 6. 近期积分流水（已修复 integralScore / myDateStr / list 解析）
            Section {
                if board.records.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("暂无积分变动记录")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                        Button("立即重新拉取积分流水") {
                            Task { await reload() }
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(board.records) { rec in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.title).font(.subheadline)
                                if !rec.timeText.isEmpty {
                                    Text(rec.timeText).font(.caption2).foregroundStyle(Color.secondary)
                                }
                            }
                            Spacer()
                            Text(rec.delta >= 0 ? "+\(rec.delta)" : "\(rec.delta)")
                                .font(.subheadline.bold().monospacedDigit())
                                .foregroundStyle(rec.delta >= 0 ? Color.green : Color.red)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("近期积分流水（\(board.records.count) 条）")
                    Spacer()
                    Button("刷新") {
                        Task { await reload() }
                    }
                    .font(.caption2)
                }
            }
        }
        .navigationTitle("每日签到与积分")
        .task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            await reload()
        }
        .refreshable { await reload() }
    }

    private func singleTaskActionButton(
        title: String,
        icon: String,
        done: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: done ? "checkmark.circle.fill" : icon)
                    .font(.subheadline)
                    .foregroundStyle(done ? Color.green : tint)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(done ? Color.secondary : Color.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }

    private func appendLog(_ text: String) {
        actionLogs.append("[\(ZeehoCloudClient.formatDate(Date(), "HH:mm:ss"))] \(text)")
    }

    private func triggerTaskByCode(_ code: String) {
        switch code {
        case "1026": performLikeTask()
        case "1024": performShareTask()
        case "1023": performPostTask()
        default: break
        }
    }

    private func reload() async {
        guard let acc = appState.activeAccount else { return }
        appState.pointsDashboard = await ZeehoCloudClient.shared.fetchPointsDashboard(token: acc.token, userId: acc.userId)
    }

    private func performAllDailyTasks() {
        guard let acc = appState.activeAccount else { return }
        isBusy = true
        activeActionText = "正在执行每日任务…"
        Task {
            appendLog("开始一键执行全部每日任务…")
            await reload()
            let cur = appState.pointsDashboard

            // 1. 签到
            if !cur.signIn.signedToday {
                activeActionText = "1/4 正在执行每日签到…"
                do {
                    let (msg, _) = try await ZeehoCloudClient.shared.performDailySignIn(token: acc.token, userId: acc.userId)
                    appendLog("✓ 签到：\(msg)")
                } catch {
                    appendLog("× 签到：\(error.localizedDescription)")
                }
            } else {
                appendLog("· 签到：今日已完成，自动跳过")
            }

            // 2. 点赞 (1026)
            if cur.tasks.first(where: { $0.code == "1026" })?.isDone != true {
                activeActionText = "2/4 正在执行点赞领分…"
                do {
                    let msg = try await ZeehoCloudClient.shared.performLikeForPoints(token: acc.token, userId: acc.userId)
                    appendLog("✓ 点赞：\(msg)")
                } catch {
                    appendLog("× 点赞：\(error.localizedDescription)")
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            } else {
                appendLog("· 点赞：今日已完成，自动跳过")
            }

            // 3. 分享 (1024)
            if cur.tasks.first(where: { $0.code == "1024" })?.isDone != true {
                activeActionText = "3/4 正在执行分享领分…"
                do {
                    let msg = try await ZeehoCloudClient.shared.performShareForPoints(token: acc.token, userId: acc.userId)
                    appendLog("✓ 分享：\(msg)")
                } catch {
                    appendLog("× 分享：\(error.localizedDescription)")
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            } else {
                appendLog("· 分享：今日已完成，自动跳过")
            }

            // 4. 发帖 (1023)
            if cur.tasks.first(where: { $0.code == "1023" })?.isDone != true {
                activeActionText = "4/4 正在执行发帖领分…"
                let text = postContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "今日骑行打卡，安全出行！"
                    : postContent
                do {
                    let msg = try await ZeehoCloudClient.shared.performPostForPoints(
                        content: text,
                        autoDeleteAfterPost: autoDeletePost,
                        token: acc.token,
                        userId: acc.userId
                    )
                    appendLog("✓ 发帖：\(msg)")
                } catch {
                    appendLog("× 发帖：\(error.localizedDescription)")
                }
            } else {
                appendLog("· 发帖：今日已完成，自动跳过")
            }

            activeActionText = "正在回读任务与积分流水…"
            await reload()
            appendLog("全部流程结束，当前总积分：\(appState.pointsDashboard.totalPoints)")
            appState.showToast("一键任务已执行完毕")
            activeActionText = ""
            isBusy = false
        }
    }

    private func performSignIn() {
        guard let acc = appState.activeAccount else { return }
        isBusy = true
        activeActionText = "正在签到…"
        Task {
            do {
                let (msg, _) = try await ZeehoCloudClient.shared.performDailySignIn(token: acc.token, userId: acc.userId)
                appendLog("✓ 签到：\(msg)")
                appState.showToast(msg)
                await reload()
            } catch {
                appendLog("× 签到：\(error.localizedDescription)")
                appState.showToast(error.localizedDescription)
            }
            activeActionText = ""
            isBusy = false
        }
    }

    private func performShareTask() {
        guard let acc = appState.activeAccount else { return }
        isBusy = true
        activeActionText = "正在分享领分…"
        Task {
            do {
                let msg = try await ZeehoCloudClient.shared.performShareForPoints(token: acc.token, userId: acc.userId)
                appendLog("✓ 分享：\(msg)")
                appState.showToast(msg)
                await reload()
            } catch {
                appendLog("× 分享：\(error.localizedDescription)")
                appState.showToast(error.localizedDescription)
            }
            activeActionText = ""
            isBusy = false
        }
    }

    private func performLikeTask() {
        guard let acc = appState.activeAccount else { return }
        isBusy = true
        activeActionText = "正在点赞领分…"
        Task {
            do {
                let msg = try await ZeehoCloudClient.shared.performLikeForPoints(token: acc.token, userId: acc.userId)
                appendLog("✓ 点赞：\(msg)")
                appState.showToast(msg)
                await reload()
            } catch {
                appendLog("× 点赞：\(error.localizedDescription)")
                appState.showToast(error.localizedDescription)
            }
            activeActionText = ""
            isBusy = false
        }
    }

    private func performPostTask() {
        guard let acc = appState.activeAccount else { return }
        isBusy = true
        activeActionText = "正在发帖领分…"
        let text = postContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "今日骑行打卡，安全出行！"
            : postContent
        Task {
            do {
                let msg = try await ZeehoCloudClient.shared.performPostForPoints(
                    content: text,
                    autoDeleteAfterPost: autoDeletePost,
                    token: acc.token,
                    userId: acc.userId
                )
                appendLog("✓ 发帖：\(msg)")
                appState.showToast(msg)
                await reload()
            } catch {
                appendLog("× 发帖：\(error.localizedDescription)")
                appState.showToast(error.localizedDescription)
            }
            activeActionText = ""
            isBusy = false
        }
    }

    private func openBlindBox() {
        guard let acc = appState.activeAccount else { return }
        isBusy = true
        activeActionText = "正在开启盲盒…"
        Task {
            do {
                let (msg, _) = try await ZeehoCloudClient.shared.openSignInBlindBox(token: acc.token, userId: acc.userId)
                appendLog("✓ 盲盒：\(msg)")
                appState.showToast(msg)
                await reload()
            } catch {
                appendLog("× 盲盒：\(error.localizedDescription)")
                appState.showToast(error.localizedDescription)
            }
            activeActionText = ""
            isBusy = false
        }
    }
}

// MARK: - 5. 消息通知中心页（1:1 对齐原版 0.26.8 官方 4 分类：3=车辆 / 1=系统 / 2=互动 / 4=交易 + 分页加载 + 单条已读与滑动删除）

struct MessageCenterView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var selectedKind = 3 // 3=车辆, 1=系统, 2=互动, 4=交易（严格对齐官方 list_v2 messageKind）
    @State private var rows: [MessageItem] = []
    @State private var currentPage = 1
    @State private var canLoadMore = false
    @State private var isLoading = true

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: appState.surfacePrefs.notificationsEnabled ? "bell.badge.fill" : "bell.slash")
                        .foregroundStyle(appState.surfacePrefs.notificationsEnabled ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.surfacePrefs.notificationsEnabled ? "已开启 iPhone 通知中心推送" : "尚未开启 iPhone 通知中心推送")
                            .font(.subheadline.weight(.semibold))
                        Text(appState.surfacePrefs.notificationsEnabled ? "收到新的云端车辆消息与充满/低电/异动时将自动弹窗并镜像到 Apple Watch" : "开启后自动把新车辆消息推送到手机通知栏和 Apple Watch")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if appState.surfacePrefs.notificationsEnabled {
                        Button("测试") {
                            AppleHaptics.light()
                            VehicleNotificationBridge.shared.sendTestNotification(vehicleName: appState.selectedVehicle?.name ?? "AE3 Pro")
                            appState.showToast("测试通知将在 2 秒内弹出")
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button("开启") {
                            AppleHaptics.light()
                            Task {
                                let granted = await VehicleNotificationBridge.shared.requestAuthorization()
                                if granted {
                                    appState.surfacePrefs.notificationsEnabled = true
                                    VehicleNotificationBridge.shared.scheduleBackgroundRefreshIfNeeded(prefs: appState.surfacePrefs)
                                    appState.showToast("已开启 iPhone 通知中心推送")
                                } else {
                                    appState.showToast("请在 iPhone 设置 → 通知中允许极核面板")
                                }
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 2)
            }

            Section {
                Picker("消息类型", selection: $selectedKind) {
                    Text("车辆").tag(3)
                    Text("系统").tag(1)
                    Text("互动").tag(2)
                    Text("交易").tag(4)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if isLoading && rows.isEmpty {
                ProgressView("正在同步消息…")
            } else if rows.isEmpty {
                ContentUnavailableView("该分类暂无消息", systemImage: "bell.slash", description: Text("可下拉刷新重新拉取极核云端通知。"))
            } else {
                ForEach(rows) { msg in
                    Button {
                        AppleHaptics.light()
                        markOneRead(msg)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 6) {
                                if !msg.isRead {
                                    Circle()
                                        .fill(Color.red)
                                        .frame(width: 7, height: 7)
                                        .padding(.top, 5)
                                }
                                Text(msg.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                Spacer(minLength: 6)
                                Text(msg.timeText)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(Color.secondary)
                            }
                            if !msg.content.isEmpty {
                                Text(msg.content)
                                    .font(.footnote)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button(role: .destructive) {
                            AppleHaptics.medium()
                            deleteOne(msg)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }

                if canLoadMore {
                    Button {
                        AppleHaptics.light()
                        Task { await loadNextPage() }
                    } label: {
                        HStack {
                            Spacer()
                            if isLoading {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("加载更多历史消息")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isLoading)
                }
            }
        }
        .navigationTitle("消息中心")
        .appleScrollEdgeHaptics()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("操作") {
                    Button("全部标为已读") {
                        AppleHaptics.medium()
                        guard let acc = appState.activeAccount else { return }
                        Task {
                            await ZeehoCloudClient.shared.markAllMessagesRead(kind: selectedKind, token: acc.token, userId: acc.userId)
                            await reload()
                            appState.showToast("当前分类已全部标为已读")
                        }
                    }
                    Button("清空当前分类消息", role: .destructive) {
                        AppleHaptics.rigid()
                        guard let acc = appState.activeAccount else { return }
                        Task {
                            await ZeehoCloudClient.shared.deleteAllMessages(kind: selectedKind, token: acc.token, userId: acc.userId)
                            await reload()
                            appState.showToast("当前分类消息已清空")
                        }
                    }
                }
            }
        }
        .onChange(of: selectedKind) { _, _ in
            AppleHaptics.selection()
        }
        .task(id: selectedKind) { await reload() }
        .refreshable {
            AppleHaptics.light()
            await reload()
        }
    }

    private func reload() async {
        guard let acc = appState.activeAccount else {
            isLoading = false
            return
        }
        if selectedKind == 3 && rows.isEmpty && !appState.messages.isEmpty {
            rows = appState.messages
        }
        isLoading = true
        currentPage = 1
        let fetched = await ZeehoCloudClient.shared.fetchMessages(kind: selectedKind, page: 1, token: acc.token, userId: acc.userId)
        rows = fetched
        canLoadMore = fetched.count >= 20
        if selectedKind == 3 {
            appState.messages = fetched
        }
        isLoading = false
    }

    private func loadNextPage() async {
        guard let acc = appState.activeAccount, !isLoading else { return }
        isLoading = true
        let next = currentPage + 1
        let more = await ZeehoCloudClient.shared.fetchMessages(kind: selectedKind, page: next, token: acc.token, userId: acc.userId)
        let existingIds = Set(rows.map(\.id))
        let fresh = more.filter { !existingIds.contains($0.id) }
        if !fresh.isEmpty {
            rows.append(contentsOf: fresh)
            currentPage = next
            canLoadMore = more.count >= 20
        } else {
            canLoadMore = false
        }
        isLoading = false
    }

    private func markOneRead(_ msg: MessageItem) {
        guard !msg.isRead, let acc = appState.activeAccount else { return }
        if let idx = rows.firstIndex(where: { $0.id == msg.id }) {
            rows[idx].isRead = true
        }
        if selectedKind == 3 {
            appState.messages = rows
        }
        Task {
            await ZeehoCloudClient.shared.markMessageRead(messageId: msg.id, kind: selectedKind, token: acc.token, userId: acc.userId)
        }
    }

    private func deleteOne(_ msg: MessageItem) {
        guard let acc = appState.activeAccount else { return }
        rows.removeAll { $0.id == msg.id }
        if selectedKind == 3 {
            appState.messages = rows
        }
        Task {
            await ZeehoCloudClient.shared.deleteMessage(messageId: msg.id, kind: selectedKind, token: acc.token, userId: acc.userId)
        }
    }
}

// MARK: - 6. 实时诊断日志查看与一键导出 .txt 页

struct DiagnosticsLogView: View {
    @ObservedObject private var logger = DiagnosticsStore.shared
    @EnvironmentObject private var appState: NativeAppState
    @State private var cachedExportContent = ""

    var body: some View {
        List {
            Section {
                if !cachedExportContent.isEmpty {
                    ShareLink(
                        item: cachedExportContent,
                        preview: SharePreview("zeeho-native-ios-log.txt")
                    ) {
                        Label("分享 / 导出完整诊断日志 (.txt)", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Button {
                        rebuildExportContent()
                    } label: {
                        Label("正在准备导出日志…", systemImage: "square.and.arrow.up")
                    }
                }

                Button("清空本地缓存日志", role: .destructive) {
                    logger.clear()
                    rebuildExportContent()
                }
            }

            Section("最新运行事件（共 \(logger.entries.count) 条）") {
                ForEach(logger.entries.prefix(150)) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(entry.tag)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(badgeColor(entry.level).opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(badgeColor(entry.level))
                            Spacer()
                            Text(entry.timestamp, style: .time)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.secondary)
                        }
                        Text(entry.message)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Color.primary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .navigationTitle("诊断日志")
        .task(id: logger.entries.count) {
            // 等待推页动画结束后再拼装完整导出文本，避免进入日志页卡顿掉帧
            try? await Task.sleep(nanoseconds: 180_000_000)
            rebuildExportContent()
        }
    }

    private func rebuildExportContent() {
        cachedExportContent = logger.exportText(
            extraSummary: "SelectedVehicle: \(appState.selectedVehicle?.name ?? "none") (VIN suffix: \(appState.selectedVehicle?.vinSuffix ?? "-"))"
        )
    }

    private func badgeColor(_ level: DiagnosticsStore.Level) -> Color {
        switch level {
        case .info: return .blue
        case .ok: return .green
        case .warn: return .orange
        case .error: return .red
        }
    }
}
