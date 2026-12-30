import SwiftUI

/// 应用内所有二级路由枚举（统一由各 Tab 独立的原生 NavigationStack 托管，支持 120Hz 原生边缘侧滑返回）
enum NativeRoute: Hashable {
    case bmsDetail
    case batteryParameters
    case batteryHistory
    case tireDetail
    case artworkSettings
    case meterWallpapers
    case meterThemes
    case offscreenNavCast
    case screenMirrorCast
    case carPlayHost
    case bluetoothGauge
    case inductiveUnlock3
    case rideMonthAll
    case rideDetail(String)
    case customModes
    case nfcCards
    case vehicleShare
    case audioMarket
    case otaInfo
    case systemSurfaces
    case pointsAndSignIn
    case messages
    case garageAndAccounts
    case diagnosticsLog
}

/// 纯 SwiftUI 根视图：
/// - 主页面使用 iOS 26/27 官方原生 `TabView` + `.tabBarMinimizeBehavior(.onScrollDown)`（上滑自动收起为原生液态玻璃圆球，零 UIKit 嵌套冲突）；
/// - 进入任何二级菜单（`currentTabDepth > 0`）时，自动通过 `.toolbar(.hidden, for: .tabBar)` 隐藏底部四格栏，并在左下角呈现液态玻璃圆球按钮，点击圆球可弹簧展开四格快捷切换胶囊。
struct NativeRootView: View {
    @StateObject private var appState = NativeAppState.shared
    @StateObject private var bmsManager = ExternalBmsManager.shared
    @StateObject private var bleManager = ZeehoBleVehicleManager.shared
    @StateObject private var batteryStore = BatteryAndRangeStore.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var tab0Path: [NativeRoute] = []
    @State private var tab1Path: [NativeRoute] = []
    @State private var tab2Path: [NativeRoute] = []
    @State private var tab3Path: [NativeRoute] = []
    @State private var subpageBarExpanded = false

    private var currentTabDepth: Int {
        switch appState.activeTabIndex {
        case 0: return tab0Path.count
        case 1: return tab1Path.count
        case 2: return tab2Path.count
        case 3: return tab3Path.count
        default: return 0
        }
    }

    var body: some View {
        ZStack {
            if !appState.isBootstrapped {
                ProgressView("正在初始化极核控制台…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
            } else if !appState.isLoggedIn {
                LoginScreenView()
            } else {
                ZStack(alignment: .bottomLeading) {
                    nativeTabsContainer

                    // 二级菜单页左下角收起态圆形按钮 + 弹簧展开四格胶囊
                    if currentTabDepth > 0 && !appState.isFullscreenOverlayPresented {
                        subpageCollapsedOverlay
                    }
                }
            }

            // 顶部浮动轻提示 Toast
            if let toast = appState.toastMessage {
                VStack {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                        .padding(.top, 12)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.spring(duration: 0.28), value: appState.toastMessage)
            }
        }
        .environmentObject(appState)
        .environmentObject(bmsManager)
        .environmentObject(bleManager)
        .environmentObject(batteryStore)
        .task {
            await appState.bootstrapIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            appState.onScenePhaseChanged(newPhase)
        }
        .onChange(of: currentTabDepth) { _, depth in
            if depth == 0 {
                subpageBarExpanded = false
            }
        }
        .alert("确认执行桌面小组件控车指令？", isPresented: Binding(
            get: { appState.pendingWidgetCommand != nil },
            set: { if !$0 { appState.pendingWidgetCommand = nil } }
        )) {
            Button("取消", role: .cancel) {
                appState.pendingWidgetCommand = nil
            }
            Button("确认执行") {
                guard let cmd = appState.pendingWidgetCommand else { return }
                appState.pendingWidgetCommand = nil
                Task {
                    switch cmd {
                    case "seat": await appState.executeRemoteControl(.openSeat)
                    case "loud": await appState.executeRemoteControl(.findHorn)
                    default: await appState.executeRemoteControl(.findFlash)
                    }
                }
            }
        } message: {
            let label: String = {
                switch appState.pendingWidgetCommand {
                case "seat": return "打开当前车辆坐垫锁"
                case "loud": return "触发鸣笛闪灯寻车"
                default: return "触发闪灯寻车"
                }
            }()
            Text("即将对 \(appState.selectedVehicle?.name ?? "当前车辆") 执行：\(label)。")
        }
    }

    // MARK: - 原生 iOS 26/27 Liquid Glass TabView（带旧版系统安全回退）

    @ViewBuilder
    private var nativeTabsContainer: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            TabView(selection: $appState.activeTabIndex) {
                Tab("车辆", systemImage: "car.fill", value: 0) {
                    tab0NavigationStack
                }
                Tab("今日行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath.fill", value: 1) {
                    tab1NavigationStack
                }
                Tab("参数", systemImage: "square.grid.2x2.fill", value: 2) {
                    tab2NavigationStack
                }
                Tab("设置", systemImage: "gearshape.fill", value: 3) {
                    tab3NavigationStack
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
            .tint(.blue)
        } else {
            legacyTabView
        }
        #else
        legacyTabView
        #endif
    }

    private var legacyTabView: some View {
        TabView(selection: $appState.activeTabIndex) {
            tab0NavigationStack
                .tabItem { Label("车辆", systemImage: "car.fill") }
                .tag(0)

            tab1NavigationStack
                .tabItem { Label("今日行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath.fill") }
                .tag(1)

            tab2NavigationStack
                .tabItem { Label("参数", systemImage: "square.grid.2x2.fill") }
                .tag(2)

            tab3NavigationStack
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(3)
        }
        .tint(.blue)
    }

    private var tab0NavigationStack: some View {
        NavigationStack(path: $tab0Path) {
            HomeTabView(path: $tab0Path)
                .navigationDestination(for: NativeRoute.self) { route in
                    destinationView(for: route, path: $tab0Path)
                        .toolbar(.hidden, for: .tabBar)
                }
        }
    }

    private var tab1NavigationStack: some View {
        NavigationStack(path: $tab1Path) {
            TodayAndRidesTabView(path: $tab1Path, initialShowAllMonth: false)
                .navigationDestination(for: NativeRoute.self) { route in
                    destinationView(for: route, path: $tab1Path)
                        .toolbar(.hidden, for: .tabBar)
                }
        }
    }

    private var tab2NavigationStack: some View {
        NavigationStack(path: $tab2Path) {
            ParametersTabView(path: $tab2Path)
                .navigationDestination(for: NativeRoute.self) { route in
                    destinationView(for: route, path: $tab2Path)
                        .toolbar(.hidden, for: .tabBar)
                }
        }
    }

    private var tab3NavigationStack: some View {
        NavigationStack(path: $tab3Path) {
            SettingsTabView(path: $tab3Path)
                .navigationDestination(for: NativeRoute.self) { route in
                    destinationView(for: route, path: $tab3Path)
                        .toolbar(.hidden, for: .tabBar)
                }
        }
    }

    // MARK: - 二级页面左下角收起圆球与临时展开胶囊（纯 SwiftUI 实现，零 UIViewController 层级侵入）

    private struct TabItemMeta: Identifiable {
        let id: Int
        let title: String
        let icon: String
    }

    private var tabMetas: [TabItemMeta] {
        [
            TabItemMeta(id: 0, title: "车辆", icon: "car.fill"),
            TabItemMeta(id: 1, title: "今日行程", icon: "point.topleft.down.to.point.bottomright.curvepath.fill"),
            TabItemMeta(id: 2, title: "参数", icon: "square.grid.2x2.fill"),
            TabItemMeta(id: 3, title: "设置", icon: "gearshape.fill"),
        ]
    }

    @ViewBuilder
    private var subpageCollapsedOverlay: some View {
        if subpageBarExpanded {
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.spring(duration: 0.28)) {
                            subpageBarExpanded = false
                        }
                    }

                HStack(spacing: 0) {
                    ForEach(tabMetas) { meta in
                        let selected = appState.activeTabIndex == meta.id
                        Button {
                            withAnimation(.spring(duration: 0.28)) {
                                subpageBarExpanded = false
                                switchToRootTab(meta.id)
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: meta.icon)
                                    .font(.system(size: 19, weight: .semibold))
                                Text(meta.title)
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(selected ? Color.blue : Color.primary.opacity(0.72))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                selected ? Color.blue.opacity(0.14) : Color.clear,
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().stroke(Color.white.opacity(0.28), lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(0.16), radius: 16, y: 6)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .transition(.scale(scale: 0.85, anchor: .bottomLeading).combined(with: .opacity))
            }
        } else {
            let activeIcon = tabMetas.first(where: { $0.id == appState.activeTabIndex })?.icon ?? "car.fill"
            Button {
                withAnimation(.spring(duration: 0.30)) {
                    subpageBarExpanded = true
                }
            } label: {
                Image(systemName: activeIcon)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(Color.blue)
                    .frame(width: 52, height: 52)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle().stroke(Color.white.opacity(0.32), lineWidth: 0.7)
                    )
                    .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
            }
            .buttonStyle(.plain)
            .padding(.leading, 20)
            .padding(.bottom, 8)
            .transition(.scale(scale: 0.75).combined(with: .opacity))
        }
    }

    private func switchToRootTab(_ idx: Int) {
        tab0Path.removeAll()
        tab1Path.removeAll()
        tab2Path.removeAll()
        tab3Path.removeAll()
        appState.activeTabIndex = idx
    }

    @ViewBuilder
    private func destinationView(for route: NativeRoute, path: Binding<[NativeRoute]>) -> some View {
        switch route {
        case .bmsDetail:
            BmsHubAndDetailView()
        case .batteryParameters:
            BatteryParametersAndLedgerView()
        case .batteryHistory:
            BatteryHistoryAndTelemetryView()
        case .tireDetail:
            TireDetailAndSettingsView()
        case .artworkSettings:
            VehicleArtworkSettingsView()
        case .meterWallpapers:
            MeterWallpaperGalleryView()
        case .meterThemes:
            MeterThemeShopView()
        case .offscreenNavCast:
            OffscreenNavCastView()
        case .screenMirrorCast:
            ScreenMirrorCastView()
        case .carPlayHost:
            CarPlayHostView()
        case .bluetoothGauge:
            BluetoothTwinGaugeView()
        case .inductiveUnlock3:
            InductiveUnlock3WizardView()
        case .rideMonthAll:
            TodayAndRidesTabView(path: path, initialShowAllMonth: true)
        case .rideDetail(let trackId):
            if let track = appState.monthRides.first(where: { $0.id == trackId }) {
                RideTrackDetailView(track: track)
            } else {
                ContentUnavailableView("未找到该段行程", systemImage: "map")
            }
        case .customModes:
            CustomDrivingModesView()
        case .nfcCards:
            NfcCardsManagementView()
        case .vehicleShare:
            VehicleShareManagementView()
        case .audioMarket:
            AudioMarketAndPushView()
        case .otaInfo:
            OtaFirmwareInfoView()
        case .systemSurfaces:
            SystemSurfacesSettingsView()
        case .pointsAndSignIn:
            PointsAndSignInView()
        case .messages:
            MessageCenterView()
        case .garageAndAccounts:
            GarageAndAccountsView()
        case .diagnosticsLog:
            DiagnosticsLogView()
        }
    }
}
