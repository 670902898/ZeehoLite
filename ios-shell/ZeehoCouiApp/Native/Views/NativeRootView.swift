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
    case rideDay(String)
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
/// - 四个 Tab 拆分为独立拥有本地 `@State path` 的宿主子视图，任意页面推页/退页绝不触发其余三个 Tab 重绘；
/// - Toast 与小组件确认弹窗拆至独立轻量子视图，彻底杜绝全局状态更新阻塞 120Hz 转场动画。
struct NativeRootView: View {
    @StateObject private var appState = NativeAppState.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: Int = 0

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

            NativeRootToastOverlay()
            NativeWidgetConfirmAlertHost()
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
    }

    // MARK: - 原生 iOS 26/27 Liquid Glass TabView（带旧版系统安全回退）

    @ViewBuilder
    private var nativeTabsContainer: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            TabView(selection: $selectedTab) {
                Tab("车辆", systemImage: "car.fill", value: 0) {
                    HomeTabStackHost(isTabActive: selectedTab == 0)
                }
                Tab("行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath.fill", value: 1) {
                    RidesTabStackHost()
                }
                Tab("参数", systemImage: "square.grid.2x2.fill", value: 2) {
                    ParametersTabStackHost()
                }
                Tab("设置", systemImage: "gearshape.fill", value: 3) {
                    SettingsTabStackHost()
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
        TabView(selection: $selectedTab) {
            HomeTabStackHost(isTabActive: selectedTab == 0)
                .tabItem { Label("车辆", systemImage: "car.fill") }
                .tag(0)

            RidesTabStackHost()
                .tabItem { Label("行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath.fill") }
                .tag(1)

            ParametersTabStackHost()
                .tabItem { Label("参数", systemImage: "square.grid.2x2.fill") }
                .tag(2)

            SettingsTabStackHost()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(3)
        }
        .tint(.blue)
    }
}

// MARK: - 独立隔离的四 Tab NavigationStack 宿主（各 Tab 独立持有 @State path，推页零波及兄弟 Tab）

private struct HomeTabStackHost: View {
    let isTabActive: Bool
    @State private var path: [NativeRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            HomeTabView(path: $path, isTabActive: isTabActive)
                .toolbar(.visible, for: .tabBar)
                .navigationDestination(for: NativeRoute.self) { route in
                    NativeRouteDestinationView(route: route, path: $path)
                        .toolbar(.hidden, for: .tabBar)
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
    }
}

private struct RidesTabStackHost: View {
    @State private var path: [NativeRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            RidesHistoryTabView(path: $path, embeddedInTab: true)
                .toolbar(.visible, for: .tabBar)
                .navigationDestination(for: NativeRoute.self) { route in
                    NativeRouteDestinationView(route: route, path: $path)
                        .toolbar(.hidden, for: .tabBar)
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
    }
}

private struct ParametersTabStackHost: View {
    @State private var path: [NativeRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            ParametersTabView(path: $path)
                .toolbar(.visible, for: .tabBar)
                .navigationDestination(for: NativeRoute.self) { route in
                    NativeRouteDestinationView(route: route, path: $path)
                        .toolbar(.hidden, for: .tabBar)
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
    }
}

private struct SettingsTabStackHost: View {
    @State private var path: [NativeRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            SettingsTabView(path: $path)
                .toolbar(.visible, for: .tabBar)
                .navigationDestination(for: NativeRoute.self) { route in
                    NativeRouteDestinationView(route: route, path: $path)
                        .toolbar(.hidden, for: .tabBar)
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
    }
}

// MARK: - 独立 Toast 与小组件确认弹窗（变更绝不触发 TabView 重建）

private struct NativeRootToastOverlay: View {
    @EnvironmentObject private var appState: NativeAppState

    var body: some View {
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
            .allowsHitTesting(false)
        }
    }
}

private struct NativeWidgetConfirmAlertHost: View {
    @EnvironmentObject private var appState: NativeAppState

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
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
}

// MARK: - 路由分发（二级页面隐藏底部栏，不渲染悬浮圆球）

private struct NativeRouteDestinationView: View {
    @EnvironmentObject private var appState: NativeAppState
    let route: NativeRoute
    @Binding var path: [NativeRoute]

    var body: some View {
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
        case .rideDay(let dateDash):
            RideDayDetailView(dateDash: dateDash, path: $path)
        case .rideMonthAll:
            RidesHistoryTabView(path: $path, embeddedInTab: false)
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

/// 一次性将二级页 UIHostingController.hidesBottomBarWhenPushed 设为 true，
/// 使 UINavigationController 在退栈时由原生过渡协调器平滑滑出底部导航栏；
/// updateUIViewController 留空，绝不在动画或重绘期间重复遍历控制器树。
private struct SubpageTabBarTransitionAnchor: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> AnchorViewController {
        AnchorViewController()
    }

    func updateUIViewController(_ uiViewController: AnchorViewController, context: Context) {}

    final class AnchorViewController: UIViewController {
        private var didConfigure = false

        override func willMove(toParent parent: UIViewController?) {
            super.willMove(toParent: parent)
            configureOnce(candidateParent: parent)
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            configureOnce(candidateParent: parent)
        }

        private func configureOnce(candidateParent: UIViewController?) {
            guard !didConfigure else { return }
            var cursor = candidateParent ?? parent
            while let vc = cursor {
                if let nav = vc.navigationController, nav.viewControllers.first !== vc {
                    if !vc.hidesBottomBarWhenPushed {
                        vc.hidesBottomBarWhenPushed = true
                    }
                    didConfigure = true
                    break
                }
                cursor = vc.parent
            }
        }
    }
}
