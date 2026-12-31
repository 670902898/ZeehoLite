import SwiftUI
import UIKit

/// 应用内所有二级路由枚举（统一由各 Tab 独立的原生 NavigationStack 托管，支持 120Hz 原生边缘侧滑返回）
enum NativeRoute: Hashable {
    case bigMap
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
/// - 主页面使用 iOS 26/27 官方原生 `TabView` + `.tabBarMinimizeBehavior(.onScrollDown)`（上滑自动收起为原生液态玻璃底栏）；
/// - 进入任何二级菜单时，仅通过原生 `.toolbar(.hidden, for: .tabBar)` 隐藏底部栏，不叠加任何悬浮圆球按钮，彻底保证 120Hz 推页流畅度；
/// - 仅在根部注入 `NativeAppState`，蓝牙/BMS/电池台账改为由对应页面局部订阅，杜绝高频蓝牙刷新触发整棵导航树重绘掉帧。
struct NativeRootView: View {
    @StateObject private var appState = NativeAppState.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var tab0Path: [NativeRoute] = []
    @State private var tab1Path: [NativeRoute] = []
    @State private var tab2Path: [NativeRoute] = []
    @State private var tab3Path: [NativeRoute] = []

    var body: some View {
        ZStack {
            if !appState.isBootstrapped {
                ProgressView("正在初始化极核控制台…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
            } else if !appState.isLoggedIn {
                LoginScreenView()
            } else {
                nativeTabsContainer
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
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .onAppear {
            appState.applyAppearanceModeToWindows()
        }
        .onChange(of: appState.appearanceMode) { _, _ in
            appState.applyAppearanceModeToWindows()
        }
        .task {
            await appState.bootstrapIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            appState.onScenePhaseChanged(newPhase)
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
                .toolbar(.visible, for: .tabBar)
                .navigationDestination(for: NativeRoute.self) { route in
                    destinationView(for: route, path: $tab0Path)
                        .toolbar(.hidden, for: .tabBar)
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
    }

    private var tab1NavigationStack: some View {
        NavigationStack(path: $tab1Path) {
            TodayAndRidesTabView(path: $tab1Path, initialShowAllMonth: false)
                .toolbar(.visible, for: .tabBar)
                .navigationDestination(for: NativeRoute.self) { route in
                    destinationView(for: route, path: $tab1Path)
                        .toolbar(.hidden, for: .tabBar)
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
    }

    private var tab2NavigationStack: some View {
        NavigationStack(path: $tab2Path) {
            ParametersTabView(path: $tab2Path)
                .toolbar(.visible, for: .tabBar)
                .navigationDestination(for: NativeRoute.self) { route in
                    destinationView(for: route, path: $tab2Path)
                        .toolbar(.hidden, for: .tabBar)
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
    }

    private var tab3NavigationStack: some View {
        NavigationStack(path: $tab3Path) {
            SettingsTabView(path: $tab3Path)
                .toolbar(.visible, for: .tabBar)
                .navigationDestination(for: NativeRoute.self) { route in
                    destinationView(for: route, path: $tab3Path)
                        .toolbar(.hidden, for: .tabBar)
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
    }

    // MARK: - 路由分发（二级页面隐藏底部栏，不渲染悬浮圆球）

    @ViewBuilder
    private func destinationView(for route: NativeRoute, path: Binding<[NativeRoute]>) -> some View {
        switch route {
        case .bigMap:
            VehicleLocationFullMapView()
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

/// 同步设置二级页 UIHostingController.hidesBottomBarWhenPushed = true，
/// 使 UINavigationController 在点击返回或侧滑退栈时由原生过渡协调器平滑滑出底部导航栏，避免退栈结束后导航栏突兀飞入。
private struct SubpageTabBarTransitionAnchor: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> AnchorViewController {
        AnchorViewController()
    }

    func updateUIViewController(_ uiViewController: AnchorViewController, context: Context) {
        uiViewController.syncHidesBottomBar()
    }

    final class AnchorViewController: UIViewController {
        override func willMove(toParent parent: UIViewController?) {
            super.willMove(toParent: parent)
            syncHidesBottomBar(candidateParent: parent)
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            syncHidesBottomBar(candidateParent: parent)
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            syncHidesBottomBar()
        }

        func syncHidesBottomBar(candidateParent: UIViewController? = nil) {
            var cursor = candidateParent ?? parent
            while let vc = cursor {
                if let nav = vc.navigationController, nav.viewControllers.first !== vc {
                    if !vc.hidesBottomBarWhenPushed {
                        vc.hidesBottomBarWhenPushed = true
                    }
                    break
                }
                cursor = vc.parent
            }
        }
    }
}
